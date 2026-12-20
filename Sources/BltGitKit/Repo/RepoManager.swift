import Foundation

/// A git repository bltgit reads from and writes to.
///
/// Every method that accepts an object ID or ref name validates it first: those
/// values arrive from the peer over the air, and go on to become arguments of a
/// local `git` invocation. See ``GitNames``.
public final class RepoManager: @unchecked Sendable {

    public let repoURL: URL
    private let git: GitRunner

    /// How many local commits are offered as `have` lines during negotiation.
    /// Enough for the peer to find a common base in normal use without making
    /// the negotiation phase long.
    public static let negotiationDepth = 32

    public init(path: String, git: GitRunner = .shared) throws {
        let expanded = (path as NSString).expandingTildeInPath
        self.repoURL = URL(fileURLWithPath: expanded).standardizedFileURL
        self.git = git
    }

    /// Creates a repository at `path`, creating the directory if needed.
    ///
    /// - Throws: ``BltGitError/targetDirectoryNotEmpty(path:)`` if `path` holds
    ///   anything already and is not itself a git repository. The original code
    ///   ran `git init` unconditionally and ignored its exit status, so cloning
    ///   into a populated directory would initialise over the top of it and then
    ///   `git reset --hard` the contents away.
    @discardableResult
    public static func initialize(at path: String,
                                  git: GitRunner = .shared) throws -> RepoManager {
        let repo = try RepoManager(path: path, git: git)
        let fm = FileManager.default

        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: repo.repoURL.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw BltGitError.targetDirectoryNotEmpty(path: repo.repoURL.path)
            }
            let contents = (try? fm.contentsOfDirectory(atPath: repo.repoURL.path)) ?? []
            let meaningful = contents.filter { $0 != ".DS_Store" }
            if !meaningful.isEmpty && !repo.isGitRepository() {
                throw BltGitError.targetDirectoryNotEmpty(path: repo.repoURL.path)
            }
        } else {
            try fm.createDirectory(at: repo.repoURL, withIntermediateDirectories: true)
        }

        if !repo.isGitRepository() {
            try git.runChecked(["init", "--quiet"], in: repo.repoURL)
        }
        return repo
    }

    // MARK: - Repository shape

    /// Whether `repoURL` is inside a git working tree.
    public func isGitRepository() -> Bool {
        guard FileManager.default.fileExists(atPath: repoURL.path) else { return false }
        return git.succeeds(["rev-parse", "--git-dir"], in: repoURL)
    }

    /// Absolute path of this repository's git directory.
    ///
    /// Resolved from git rather than assumed to be `<repo>/.git`, because that
    /// assumption is wrong for a bare repository, for a linked worktree, and
    /// whenever `.git` is a file pointing elsewhere.
    public func gitDirectory() throws -> URL {
        let result = try git.runChecked(["rev-parse", "--absolute-git-dir"], in: repoURL)
        return URL(fileURLWithPath: result.output)
    }

    /// Whether the working tree or index has changes that are not committed.
    public func hasUncommittedChanges() -> Bool {
        guard let result = try? git.run(["status", "--porcelain", "--untracked-files=no"], in: repoURL),
              result.succeeded
        else { return false }
        return !result.output.isEmpty
    }

    // MARK: - Refs

    /// Every ref in the repository, as `[refName: objectID]`.
    ///
    /// Malformed entries are dropped rather than trusted: `show-ref` output is
    /// local, but this map also carries refs that came in from a peer.
    public func allRefs() throws -> [String: String] {
        // `show-ref` exits 1 with no output when a repository has no refs yet,
        // which is normal for a fresh `git init`, not an error.
        let result = try git.run(["show-ref"], in: repoURL)
        guard result.succeeded else { return [:] }

        var refs: [String: String] = [:]
        for line in result.lines {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let (hash, name) = (parts[0], parts[1])
            guard GitNames.isValidHash(hash), GitNames.isValidRefName(name) else { continue }
            refs[name] = hash
        }
        return refs
    }

    /// The refs bltgit advertises to a peer: branches and tags only.
    ///
    /// Remote-tracking refs are excluded. Advertising them — which `allRefs()`
    /// did, because the old code advertised everything `show-ref` printed — made
    /// the peer write our `refs/remotes/bltgit/*` over its own, so each device's
    /// record of the other became a copy of our record of it, and
    /// `bltgit status` reported branches that were never compared.
    public func advertisableRefs() throws -> [String: String] {
        try allRefs().filter { GitNames.isTransferableRef($0.key) }
    }

    /// The branch HEAD points at, for example `refs/heads/main`.
    ///
    /// - Returns: `nil` when HEAD is detached, rather than the old fallback of
    ///   pretending it is `refs/heads/main`. That fallback made `push` target a
    ///   branch the user was not on.
    public func currentBranchRef() -> String? {
        guard let result = try? git.run(["symbolic-ref", "--quiet", "HEAD"], in: repoURL),
              result.succeeded
        else { return nil }
        let name = result.output
        return GitNames.isValidRefName(name) ? name : nil
    }

    /// The object ID HEAD resolves to, or `nil` in a repository with no commits.
    ///
    /// `git show-ref` — which ``allRefs()`` is built on — does not list HEAD, so
    /// looking HEAD up in that map always failed. `GitClient.push` did exactly
    /// that, which is why push reported "Nothing to push (no HEAD)" in every
    /// repository, including ones with commits to push.
    public func headCommit() -> String? {
        guard let result = try? git.run(["rev-parse", "--verify", "--quiet", "HEAD"], in: repoURL),
              result.succeeded
        else { return nil }
        let hash = result.output
        return GitNames.isValidHash(hash) ? hash : nil
    }

    // MARK: - Commits

    /// Recent commit IDs, offered to the peer as `have` lines.
    public func recentCommits(limit: Int = RepoManager.negotiationDepth) throws -> [String] {
        let result = try git.run(
            ["rev-list", "--max-count=\(max(1, limit))", "--all"], in: repoURL)
        guard result.succeeded else { return [] }
        return result.lines.filter(GitNames.isValidHash)
    }

    /// Recent commits as display lines: `<short hash>  <author>  <when>  <subject>`.
    public func gitLog(maxCount: Int = 20) throws -> [String] {
        let result = try git.run([
            "log",
            "--max-count=\(max(1, maxCount))",
            "--pretty=format:%h  %an  %ar  %s",
            "HEAD",
        ], in: repoURL)
        guard result.succeeded else { return [] }
        return result.lines
    }

    /// Whether the object store holds `hash`.
    public func hasObject(_ hash: String) -> Bool {
        guard GitNames.isValidHash(hash) else { return false }
        return git.succeeds(["cat-file", "-e", "\(hash)^{object}"], in: repoURL)
    }

    /// Whether `ancestor` is reachable from `descendant` (or equal to it).
    public func isAncestor(_ ancestor: String, of descendant: String) -> Bool {
        guard GitNames.isValidHash(ancestor), GitNames.isValidHash(descendant) else { return false }
        return git.succeeds(["merge-base", "--is-ancestor", ancestor, descendant], in: repoURL)
    }

    /// Number of commits reachable from `to` but not from `from`.
    public func revListCount(from: String, to: String) -> Int {
        guard GitNames.isValidHash(from), GitNames.isValidHash(to) else { return 0 }
        // `--` terminates options, so even a value that slipped validation
        // cannot be read as a flag.
        guard let result = try? git.run(["rev-list", "--count", "\(from)..\(to)", "--"], in: repoURL),
              result.succeeded,
              let count = Int(result.output)
        else { return 0 }
        return count
    }

    /// Whether advancing `branch` to `newHash` would be a fast-forward.
    ///
    /// True when the branch does not exist yet, or when its current tip is an
    /// ancestor of `newHash`. False means the local branch holds commits the new
    /// tip does not, so moving the ref would orphan them.
    public func isFastForward(branch: String, to newHash: String) throws -> Bool {
        guard GitNames.isValidHash(newHash) else { return false }
        guard let current = try allRefs()[branch] else { return true }
        if current == newHash { return true }
        guard hasObject(current), hasObject(newHash) else { return false }
        return isAncestor(current, of: newHash)
    }

    // MARK: - Packs

    /// Builds a packfile containing everything reachable from `wants` but not
    /// from `haves`.
    public func generatePack(wants: [String], haves: [String]) throws -> Data {
        let validWants = try wants.map { try GitNames.requireHash($0, context: "pack request") }
        guard !validWants.isEmpty else { return Data() }
        let validHaves = haves.filter { GitNames.isNonZeroHash($0) && hasObject($0) }

        var revisions = validWants.map { "\($0)\n" }.joined()
        revisions += validHaves.map { "^\($0)\n" }.joined()

        // The revision list is a handful of object IDs, so a pipe is safe here;
        // it is git's *output* that can be large, and that is read to EOF before
        // waiting on the process.
        let inPipe = Pipe()
        let process = Process()
        process.executableURL = git.executable
        process.arguments = ["pack-objects", "--stdout", "--revs", "--delta-base-offset", "--quiet"]
        process.currentDirectoryURL = repoURL
        process.standardInput = inPipe

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw BltGitError.gitUnavailable(path: git.executable.path)
        }

        try? inPipe.fileHandleForWriting.write(contentsOf: Data(revisions.utf8))
        try? inPipe.fileHandleForWriting.close()

        final class Box: @unchecked Sendable { var data = Data() }
        let errorBox = Box()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            errorBox.data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            drained.signal()
        }

        let pack = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        drained.wait()

        guard process.terminationStatus == 0 else {
            throw BltGitError.gitCommandFailed(
                command: "pack-objects",
                status: process.terminationStatus,
                message: String(decoding: errorBox.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return pack
    }

    /// Imports a received packfile into this repository's object store.
    ///
    /// Hands the pack to `git index-pack --stdin`, which writes both the pack
    /// and its index into the repository's own pack directory under git's
    /// canonical naming. The original code ran `index-pack` on a file in
    /// `/tmp` and then moved the results into `<repo>/.git/objects/pack` by
    /// hand, which put them in the wrong place for a bare repository or a linked
    /// worktree, and skipped the `.keep`/naming conventions git relies on.
    ///
    /// `--fix-thin` lets a peer send a thin pack — one whose deltas are based on
    /// objects the receiver already has — and completes it on arrival.
    public func applyPack(data: Data) throws {
        guard !data.isEmpty else {
            throw BltGitError.transferFailed("the peer sent an empty pack")
        }

        let fm = FileManager.default
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bltgit-\(UUID().uuidString).pack")
        try data.write(to: scratch, options: .atomic)
        defer { try? fm.removeItem(at: scratch) }

        guard let handle = try? FileHandle(forReadingFrom: scratch) else {
            throw BltGitError.transferFailed("could not stage the received pack for import")
        }
        defer { try? handle.close() }

        // stdin is a file, not a pipe, so there is nothing to deadlock on no
        // matter how large the pack is.
        try git.runChecked(["index-pack", "--fix-thin", "--stdin"],
                           in: repoURL,
                           standardInput: handle)
    }

    // MARK: - Ref updates

    /// Points `name` at `hash`.
    public func updateRef(name: String, hash: String) throws {
        let ref = try GitNames.requireRefName(name, context: "ref update")
        let target = try GitNames.requireHash(hash, context: "ref update")
        guard hasObject(target) else {
            throw BltGitError.protocolViolation(
                "cannot set \(ref): object \(target) is not in the repository")
        }
        try git.runChecked(["update-ref", "--", ref, target], in: repoURL)
    }

    /// Deletes `name`.
    public func deleteRef(name: String) throws {
        let ref = try GitNames.requireRefName(name, context: "ref delete")
        try git.runChecked(["update-ref", "-d", "--", ref], in: repoURL)
    }

    /// Points HEAD at `refName`.
    public func setHead(to refName: String) throws {
        let ref = try GitNames.requireRefName(refName, context: "HEAD update")
        try git.runChecked(["symbolic-ref", "HEAD", ref], in: repoURL)
    }

    // MARK: - Working tree

    /// Resets the index and working tree to HEAD.
    ///
    /// - Parameter allowDiscardingChanges: `reset --hard` destroys uncommitted
    ///   work, so this refuses to run on a dirty tree unless the caller has
    ///   established that is wanted. `pull` used to call the equivalent
    ///   unconditionally, and `try?`-swallow the result.
    public func checkout(allowDiscardingChanges: Bool = false) throws {
        if !allowDiscardingChanges && hasUncommittedChanges() {
            throw BltGitError.workingTreeDirty(path: repoURL.path)
        }
        try git.runChecked(["reset", "--hard", "--quiet", "HEAD"], in: repoURL)
    }

    /// Diff between `HEAD` and `ref`, or `nil` if `ref` does not resolve.
    public func diff(against ref: String) throws -> String? {
        let target = try GitNames.requireRefName(ref, context: "diff")
        guard git.succeeds(["rev-parse", "--verify", "--quiet", "\(target)^{commit}"], in: repoURL) else {
            return nil
        }
        let result = try git.runChecked(["diff", "HEAD", target, "--"], in: repoURL)
        return result.output
    }
}
