import Foundation

/// Drives one bltgit session as the client.
///
/// One instance performs exactly one operation, because each one consumes the
/// server's ref advertisement and then sends a single request.
public final class GitClient: @unchecked Sendable {

    /// Namespace bltgit keeps its remote-tracking refs under.
    public static let trackingPrefix = "refs/remotes/bltgit/"

    private let stream: DataStream
    private let repo: RepoManager
    private let resumeStore: ResumeStore?

    /// Receives progress and status text.
    private let onNote: (@Sendable (String) -> Void)?

    /// Whether to draw a progress bar for packfile transfer.
    private let showsProgress: Bool

    /// - Parameters:
    ///   - resumeStore: where interrupted receives are checkpointed. `nil`
    ///     disables resume.
    ///   - showsProgress: draw a transfer progress bar.
    ///   - onNote: receives status text. `nil` stays silent, which is what
    ///     tests want; the CLI passes a printer.
    public init(stream: DataStream,
                repo: RepoManager,
                resumeStore: ResumeStore? = ResumeStore.shared,
                showsProgress: Bool = true,
                onNote: (@Sendable (String) -> Void)? = { print($0) }) {
        self.stream = stream
        self.repo = repo
        self.resumeStore = resumeStore
        self.showsProgress = showsProgress
        self.onNote = onNote
    }

    // MARK: - Results

    /// What a fetch brought in.
    public struct FetchResult: Equatable, Sendable {
        /// Tracking refs that now exist or moved, as `[refName: hash]`.
        public var updatedTrackingRefs: [String: String] = [:]
        /// The peer's advertisement.
        public var advertisement = WireProtocol.Advertisement()
        /// Bytes of packfile received.
        public var packBytes = 0
        /// True when the peer had nothing we did not already hold.
        public var alreadyUpToDate: Bool { packBytes == 0 }
    }

    /// What a pull did to the local branch.
    public enum PullOutcome: Equatable, Sendable {
        /// Nothing to do; the branch already matched.
        case upToDate
        /// The branch was fast-forwarded to `hash`, advancing `commits` commits.
        case fastForwarded(branch: String, to: String, commits: Int)
        /// A fresh repository was populated from the peer.
        case cloned(branch: String, to: String)
        /// The peer has commits, but the local branch has commits of its own.
        case diverged(branch: String, ahead: Int, behind: Int)
    }

    /// One line of a `status` comparison.
    public struct BranchStatus: Equatable, Sendable {
        public let branch: String
        public let label: String
    }

    /// What the server said about a push.
    public struct PushResult: Equatable, Sendable {
        public var accepted: [String] = []
        public var rejected: [(ref: String, reason: String)] = []
        public var alreadyUpToDate = false
        public var packBytes = 0

        public static func == (lhs: PushResult, rhs: PushResult) -> Bool {
            lhs.accepted == rhs.accepted
                && lhs.alreadyUpToDate == rhs.alreadyUpToDate
                && lhs.packBytes == rhs.packBytes
                && lhs.rejected.map(\.ref) == rhs.rejected.map(\.ref)
                && lhs.rejected.map(\.reason) == rhs.rejected.map(\.reason)
        }
    }

    // MARK: - fetch

    /// Downloads new objects into `refs/remotes/bltgit/<branch>`, leaving local
    /// branches and the working tree untouched.
    @discardableResult
    public func fetch() async throws -> FetchResult {
        let advertisement = try await readAdvertisement()
        var result = FetchResult(advertisement: advertisement)

        // Ask for every advertised object we do not already hold. The original
        // code compared the peer's ref against the local ref *of the same name*
        // (`localRefs[name] != hash`), which asks the wrong question: a branch
        // can differ while we already hold the objects — after a previous fetch,
        // for instance — and then bltgit re-downloaded the whole pack.
        let wants = advertisement.refs.values
            .filter { !repo.hasObject($0) }
            .reduce(into: Set<String>()) { $0.insert($1) }

        guard !wants.isEmpty else {
            try await sendRequest(.fetch, arguments: [])
            // The server reads haves then returns on an empty want list.
            try await stream.write(data: PktLine.encode("done\n"))
            result.updatedTrackingRefs = try updateTrackingRefs(from: advertisement)
            return result
        }

        try await sendRequest(.fetch, arguments: wants.sorted().map { "want \($0)\n" })

        for have in try repo.recentCommits() {
            try await stream.write(data: try PktLine.encode("have \(have)\n"))
        }
        try await stream.write(data: try PktLine.encode("done\n"))

        // The server answers "done" with NAK before the pack transfer.
        guard let ackData = try await PktLine.decodeFrom(stream: stream) else {
            throw BltGitError.protocolViolation("the peer sent no acknowledgement before the pack")
        }
        let ack = String(decoding: ackData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ack == "NAK" || ack.hasPrefix("ACK") else {
            throw BltGitError.protocolViolation(
                "expected NAK before the pack, got \"\(GitNames.truncatedForLog(ack))\"")
        }

        onNote?("Receiving pack...")
        let pack = try await receivePack()
        result.packBytes = pack.count

        try repo.applyPack(data: pack)
        result.updatedTrackingRefs = try updateTrackingRefs(from: advertisement)
        return result
    }

    /// Writes the peer's branches into our tracking namespace, and its tags into
    /// `refs/tags/`. Only refs whose objects actually arrived are written.
    private func updateTrackingRefs(from advertisement: WireProtocol.Advertisement) throws -> [String: String] {
        let existing = try repo.allRefs()
        var updated: [String: String] = [:]

        for (name, hash) in advertisement.refs.sorted(by: { $0.key < $1.key }) {
            guard repo.hasObject(hash) else { continue }

            let target: String
            if name.hasPrefix("refs/heads/") {
                target = Self.trackingPrefix + GitNames.shortBranchName(name)
            } else if name.hasPrefix("refs/tags/") {
                target = name
            } else {
                continue
            }

            guard existing[target] != hash else { continue }
            try repo.updateRef(name: target, hash: hash)
            updated[target] = hash
        }
        return updated
    }

    // MARK: - pull

    /// Fetches, then fast-forwards the current branch and updates the working tree.
    ///
    /// - Parameter allowCheckoutOverDirtyTree: permit `git reset --hard` to
    ///   discard uncommitted changes. Off by default.
    ///
    /// The first version of this method force-set every local branch to the
    /// peer's hash and then ran `git reset --hard HEAD`, swallowing the result
    /// with `try?`. On a branch with local commits, or a tree with uncommitted
    /// edits, that silently destroyed work. Pull is now fast-forward only: when
    /// the branches have diverged it reports that and leaves the fetched commits
    /// in the tracking refs for the user to merge.
    @discardableResult
    public func pull(allowCheckoutOverDirtyTree: Bool = false) async throws -> (FetchResult, PullOutcome) {
        let localHead = repo.headCommit()
        let result = try await fetch()

        // A repository with no commits yet: adopt the peer's branches and HEAD.
        guard localHead != nil else {
            let outcome = try populateFreshRepository(from: result)
            return (result, outcome)
        }

        guard let branchRef = repo.currentBranchRef() else {
            throw BltGitError.protocolViolation(
                "HEAD is detached; check out a branch before pulling")
        }
        let branch = GitNames.shortBranchName(branchRef)
        let trackingRef = Self.trackingPrefix + branch

        guard let remoteHash = try repo.allRefs()[trackingRef] else {
            onNote?("The peer has no branch named \(branch); nothing to pull.")
            return (result, .upToDate)
        }

        let localHash = try repo.allRefs()[branchRef]
        if localHash == remoteHash { return (result, .upToDate) }

        if let localHash, !repo.isAncestor(localHash, of: remoteHash) {
            let ahead = repo.revListCount(from: remoteHash, to: localHash)
            let behind = repo.revListCount(from: localHash, to: remoteHash)
            return (result, .diverged(branch: branch, ahead: ahead, behind: behind))
        }

        let advanced = localHash.map { repo.revListCount(from: $0, to: remoteHash) } ?? 0

        // Decide on the working tree *before* the ref moves. Afterwards the
        // index still describes the old commit, so `git status` reports every
        // file the fast-forward touches as a staged change — and a dirty-tree
        // check made at that point would refuse every fast-forward there is.
        if repo.hasUncommittedChanges() && !allowCheckoutOverDirtyTree {
            throw BltGitError.workingTreeDirty(path: repo.repoURL.path)
        }

        try repo.updateRef(name: branchRef, hash: remoteHash)
        // The tree was clean a moment ago, or the caller asked to overwrite it,
        // so the reset is already sanctioned.
        try repo.checkout(allowDiscardingChanges: true)

        return (result, .fastForwarded(branch: branch, to: remoteHash, commits: advanced))
    }

    /// Sets up a repository that had no commits of its own.
    private func populateFreshRepository(from result: FetchResult) throws -> PullOutcome {
        let advertisement = result.advertisement
        guard !advertisement.refs.isEmpty else {
            onNote?("The peer's repository has no commits.")
            return .upToDate
        }

        // Create local branches to match the peer's.
        for (name, hash) in advertisement.refs.sorted(by: { $0.key < $1.key })
        where name.hasPrefix("refs/heads/") {
            guard repo.hasObject(hash) else { continue }
            try repo.updateRef(name: name, hash: hash)
        }

        guard let branchRef = Self.branchToCheckOut(advertisement: advertisement) else {
            onNote?("The peer advertised no branches to check out.")
            return .upToDate
        }
        guard let hash = advertisement.refs[branchRef], repo.hasObject(hash) else {
            return .upToDate
        }

        try repo.setHead(to: branchRef)
        // A fresh repository has nothing to lose, so the checkout is safe.
        try repo.checkout(allowDiscardingChanges: true)
        return .cloned(branch: GitNames.shortBranchName(branchRef), to: hash)
    }

    /// Picks which branch a fresh clone should check out.
    ///
    /// Prefers whatever the peer said its HEAD is on. Without that it falls back
    /// to `main`, then `master`, then the alphabetically first branch — always
    /// deterministic, never "whichever the dictionary yielded first".
    static func branchToCheckOut(advertisement: WireProtocol.Advertisement) -> String? {
        let branches = advertisement.refs.keys.filter { $0.hasPrefix("refs/heads/") }.sorted()
        guard !branches.isEmpty else { return nil }
        if let head = advertisement.headRef, branches.contains(head) { return head }
        for preferred in ["refs/heads/main", "refs/heads/master"] where branches.contains(preferred) {
            return preferred
        }
        return branches.first
    }

    // MARK: - push

    /// Sends the current branch's commits to the peer.
    @discardableResult
    public func push() async throws -> PushResult {
        let advertisement = try await readAdvertisement()

        guard let headHash = repo.headCommit() else {
            throw BltGitError.protocolViolation("nothing to push: this repository has no commits")
        }
        guard let branchRef = repo.currentBranchRef() else {
            throw BltGitError.protocolViolation("HEAD is detached; check out a branch before pushing")
        }

        let remoteHash = advertisement.refs[branchRef]
        var result = PushResult()

        if remoteHash == headHash {
            result.alreadyUpToDate = true
            // Still send a well-formed request so the server's session ends
            // cleanly instead of blocking until the link drops.
            try await sendRequest(.refs, arguments: [])
            return result
        }

        // Refuse to ask the peer to discard history. The peer enforces this too,
        // but failing here gives a better message than a rejection report.
        if let remoteHash, repo.hasObject(remoteHash), !repo.isAncestor(remoteHash, of: headHash) {
            throw BltGitError.nonFastForward(branch: branchRef)
        }

        let oldHash = remoteHash ?? GitNames.zeroHash
        try await sendRequest(.push, arguments: [
            "update \(oldHash) \(headHash) \(branchRef)\n"
        ])

        let haves = remoteHash.map { [$0] } ?? []
        let pack = try repo.generatePack(wants: [headHash], haves: haves)
        result.packBytes = pack.count
        onNote?("Sending pack (\(pack.count) bytes)...")
        try await sendPack(pack)

        // Read the server's status report.
        while let lineData = try await PktLine.decodeFrom(stream: stream) {
            let line = String(decoding: lineData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fields = line.split(separator: " ", maxSplits: 1).map(String.init)
            switch fields.first {
            case "ok":
                if fields.count >= 2 { result.accepted.append(fields[1]) }
            case "ng":
                let rest = fields.count >= 2 ? fields[1] : ""
                let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
                result.rejected.append((ref: parts.first ?? "",
                                        reason: parts.count >= 2 ? parts[1] : "rejected"))
            case "unpack":
                if fields.count >= 2, fields[1] != "ok" {
                    throw BltGitError.transferFailed("the peer could not index the pack: \(fields[1])")
                }
            default:
                continue
            }
        }
        return result
    }

    // MARK: - log

    /// Returns the peer's recent commit history as display lines.
    public func log(count: Int = 20) async throws -> [String] {
        _ = try await readAdvertisement()
        try await sendRequest(.log, arguments: ["count \(max(1, count))\n"])

        var lines: [String] = []
        let maxLines = 10_000
        while let lineData = try await PktLine.decodeFrom(stream: stream) {
            guard lines.count < maxLines else {
                throw BltGitError.protocolViolation("the peer sent more than \(maxLines) log lines")
            }
            lines.append(String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        return lines
    }

    // MARK: - status

    /// Compares local branches with the peer's, transferring no object data.
    public func status(deviceName: String) async throws -> [BranchStatus] {
        let advertisement = try await readAdvertisement()
        try await sendRequest(.refs, arguments: [])

        let localRefs = try repo.allRefs()
        var statuses: [BranchStatus] = []

        for (name, remoteHash) in advertisement.refs.sorted(by: { $0.key < $1.key })
        where name.hasPrefix("refs/heads/") {
            let branch = GitNames.shortBranchName(name)

            guard let localHash = localRefs[name] else {
                statuses.append(.init(branch: branch, label: "remote only (not cloned locally)"))
                continue
            }
            if localHash == remoteHash {
                statuses.append(.init(branch: branch, label: "up to date"))
                continue
            }
            guard repo.hasObject(remoteHash) else {
                statuses.append(.init(
                    branch: branch,
                    label: "remote has new commits (run bltgit fetch \(deviceName))"))
                continue
            }

            let ahead = repo.isAncestor(remoteHash, of: localHash)
            let behind = repo.isAncestor(localHash, of: remoteHash)
            switch (ahead, behind) {
            case (true, false):
                let n = repo.revListCount(from: remoteHash, to: localHash)
                statuses.append(.init(branch: branch, label: "\(n) commit\(n == 1 ? "" : "s") ahead"))
            case (false, true):
                let n = repo.revListCount(from: localHash, to: remoteHash)
                statuses.append(.init(branch: branch, label: "\(n) commit\(n == 1 ? "" : "s") behind"))
            default:
                let a = repo.revListCount(from: remoteHash, to: localHash)
                let b = repo.revListCount(from: localHash, to: remoteHash)
                statuses.append(.init(branch: branch, label: "diverged (\(a) ahead, \(b) behind)"))
            }
        }

        for name in localRefs.keys.sorted()
        where name.hasPrefix("refs/heads/") && advertisement.refs[name] == nil {
            statuses.append(.init(branch: GitNames.shortBranchName(name), label: "local only"))
        }

        return statuses.sorted { $0.branch < $1.branch }
    }

    /// Renders ``status(deviceName:)`` output as an aligned block of text.
    public static func formatStatus(_ statuses: [BranchStatus]) -> String {
        guard !statuses.isEmpty else { return "No branches found." }
        let width = statuses.map(\.branch.count).max() ?? 0
        return statuses.map { status in
            let padding = String(repeating: " ", count: width - status.branch.count + 2)
            return "  \(status.branch)\(padding)\(status.label)"
        }.joined(separator: "\n")
    }

    // MARK: - Private

    /// Reads the peer's ref advertisement up to its flush packet.
    private func readAdvertisement() async throws -> WireProtocol.Advertisement {
        var advertisement = WireProtocol.Advertisement()
        let maxRefs = 100_000
        var seen = 0
        while let lineData = try await PktLine.decodeFrom(stream: stream) {
            seen += 1
            guard seen <= maxRefs else {
                throw BltGitError.protocolViolation("the peer advertised more than \(maxRefs) refs")
            }
            WireProtocol.parseAdvertisementLine(
                String(decoding: lineData, as: UTF8.self), into: &advertisement)
        }
        return advertisement
    }

    private func sendRequest(_ operation: WireProtocol.Operation, arguments: [String]) async throws {
        try await stream.write(data: try PktLine.encode(WireProtocol.requestLine(operation)))
        for argument in arguments {
            try await stream.write(data: try PktLine.encode(argument))
        }
        try await stream.write(data: PktLine.flush)
    }

    /// Adapts a ``ProgressReporter`` to ``ChunkedTransfer``'s progress callback.
    ///
    /// Spelled out rather than inlined as `reporter.map { ... }`, which the type
    /// checker cannot infer a `@Sendable` closure type for.
    private static func progressCallback(
        _ reporter: ProgressReporter?
    ) -> (@Sendable (Int) -> Void)? {
        guard let reporter else { return nil }
        return { reporter.update(bytesDiff: $0) }
    }

    private func sendPack(_ pack: Data) async throws {
        let reporter = showsProgress ? ProgressReporter(totalBytes: pack.count) : nil
        defer { reporter?.finish() }
        try await ChunkedTransfer(
            stream: stream,
            resumeStore: resumeStore,
            onProgress: Self.progressCallback(reporter),
            onNote: onNote
        ).send(data: pack)
    }

    private func receivePack() async throws -> Data {
        let reporter = showsProgress ? ProgressReporter() : nil
        defer { reporter?.finish() }
        return try await ChunkedTransfer(
            stream: stream,
            resumeStore: resumeStore,
            onProgress: Self.progressCallback(reporter),
            onNote: onNote
        ).receive()
    }
}
