import Foundation

/// Serves one bltgit session to a connected peer.
///
/// One instance handles exactly one session: advertise refs, read the peer's
/// request, carry it out, return. The caller closes the stream.
public final class GitServer: @unchecked Sendable {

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

    /// Handles one request from the peer.
    ///
    /// - Returns: the operation that was served, which lets a caller log or
    ///   meter sessions by kind.
    @discardableResult
    public func serve() async throws -> WireProtocol.Operation {
        try await advertiseRefs()

        let request = try await readRequest()
        switch request.operation {
        case .refs:
            // The client only wanted the advertisement. Nothing more to do.
            onNote?("Served ref advertisement.")
            return .refs
        case .log:
            try await serveLog(count: request.logCount)
            return .log
        case .fetch:
            try await serveFetch(wants: request.wants)
            return .fetch
        case .push:
            try await servePush(updates: request.updates)
            return .push
        }
    }

    // MARK: - Advertisement

    private func advertiseRefs() async throws {
        let refs = try repo.advertisableRefs()
        let lines = WireProtocol.advertisementLines(refs: refs, headRef: repo.currentBranchRef())
        for line in lines {
            try await stream.write(data: try PktLine.encode(line))
        }
        try await stream.write(data: PktLine.flush)
    }

    // MARK: - Request parsing

    private struct Request {
        var operation: WireProtocol.Operation
        var wants: [String] = []
        var updates: [WireProtocol.RefUpdate] = []
        var logCount = 20
    }

    /// Reads the request line and its arguments, up to the terminating flush.
    private func readRequest() async throws -> Request {
        guard let first = try await PktLine.decodeFrom(stream: stream) else {
            throw BltGitError.protocolViolation("the peer sent no request")
        }
        let operation = try WireProtocol.parseRequestLine(Self.text(first))
        var request = Request(operation: operation)

        // Bound how many argument lines a peer can send before the flush, so a
        // misbehaving one cannot make the server accumulate without limit.
        let maxArgumentLines = 10_000
        var seen = 0

        while let lineData = try await PktLine.decodeFrom(stream: stream) {
            seen += 1
            guard seen <= maxArgumentLines else {
                throw BltGitError.protocolViolation(
                    "the peer sent more than \(maxArgumentLines) request lines")
            }
            let line = Self.text(lineData).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let fields = line.split(separator: " ").map(String.init)

            switch (operation, fields.first) {
            case (.fetch, "want"):
                guard fields.count >= 2 else {
                    throw BltGitError.protocolViolation("malformed want line")
                }
                request.wants.append(try GitNames.requireHash(fields[1], context: "want"))

            case (.push, "update"):
                guard fields.count >= 4 else {
                    throw BltGitError.protocolViolation("malformed update line")
                }
                request.updates.append(WireProtocol.RefUpdate(
                    oldHash: try GitNames.requireHash(fields[1], context: "update (old)"),
                    newHash: try GitNames.requireHash(fields[2], context: "update (new)"),
                    refName: try GitNames.requireRefName(fields[3], context: "update (ref)")))

            case (.log, "count"):
                if fields.count >= 2, let count = Int(fields[1]), count > 0 {
                    request.logCount = min(count, 1000)
                }

            default:
                // Unknown arguments are ignored rather than fatal, so a newer
                // client can add optional hints without breaking an older server.
                continue
            }
        }
        return request
    }

    // MARK: - Operations

    private func serveLog(count: Int) async throws {
        let lines = (try? repo.gitLog(maxCount: count)) ?? []
        if lines.isEmpty {
            try await stream.write(data: try PktLine.encode("(no commits yet)\n"))
        } else {
            for line in lines {
                // A commit subject is not length-bounded, so this must be able
                // to span packets rather than overflow the length prefix.
                for packet in PktLine.encodeChunked(line + "\n") {
                    try await stream.write(data: packet)
                }
            }
        }
        try await stream.write(data: PktLine.flush)
        onNote?("Served \(lines.count) log line(s).")
    }

    private func serveFetch(wants: [String]) async throws {
        // Phase 2: the client's haves, terminated by "done". These bytes must be
        // consumed before the packfile transfer starts, or they are read as the
        // transfer's session header.
        var haves: [String] = []
        let maxHaves = 10_000
        while let lineData = try await PktLine.decodeFrom(stream: stream) {
            let line = Self.text(lineData).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("done") { break }
            let fields = line.split(separator: " ").map(String.init)
            if fields.first == "have", fields.count >= 2, GitNames.isValidHash(fields[1]) {
                guard haves.count < maxHaves else {
                    throw BltGitError.protocolViolation("the peer sent more than \(maxHaves) have lines")
                }
                haves.append(fields[1])
            }
        }

        guard !wants.isEmpty else {
            onNote?("Client needs nothing.")
            return
        }

        // Only serve objects we actually hold; a peer must not be able to probe
        // for arbitrary object IDs.
        let servable = wants.filter { repo.hasObject($0) }
        guard !servable.isEmpty else {
            throw BltGitError.protocolViolation("the peer asked for objects this repository does not have")
        }

        let pack = try repo.generatePack(wants: servable, haves: haves)
        onNote?("Sending pack (\(pack.count) bytes)...")

        try await stream.write(data: try PktLine.encode("NAK\n"))
        try await transfer(send: pack)
        onNote?("Pull served.")
    }

    private func servePush(updates: [WireProtocol.RefUpdate]) async throws {
        guard !updates.isEmpty else {
            onNote?("Push with no ref updates; nothing to do.")
            try await stream.write(data: try PktLine.encode("unpack ok\n"))
            try await stream.write(data: PktLine.flush)
            return
        }

        onNote?("Receiving push pack...")
        let pack = try await transferReceive()

        var report: [String] = []
        do {
            if !pack.isEmpty {
                try repo.applyPack(data: pack)
            }
            report.append("unpack ok\n")

            for update in updates {
                do {
                    try apply(update)
                    report.append("ok \(update.refName)\n")
                } catch {
                    report.append("ng \(update.refName) \(Self.reportReason(error))\n")
                }
            }
            onNote?("Push applied.")
        } catch {
            // A pack that will not index means no ref can be updated.
            report = ["unpack \(Self.reportReason(error))\n"]
            report += updates.map { "ng \($0.refName) unpack failed\n" }
            onNote?("Push failed: \(error)")
        }

        for line in report {
            for packet in PktLine.encodeChunked(line) {
                try await stream.write(data: packet)
            }
        }
        try await stream.write(data: PktLine.flush)
    }

    /// Applies one pushed ref update, refusing anything that would lose history.
    ///
    /// A push that is not a fast-forward is rejected rather than applied. The
    /// first version called `updateRef` for every command it received, so a peer
    /// could move any branch to any commit it liked and orphan whatever was
    /// there — a `git push --force` that the receiving side never agreed to.
    private func apply(_ update: WireProtocol.RefUpdate) throws {
        let currentRefs = try repo.allRefs()
        let current = currentRefs[update.refName]

        if update.isDelete {
            throw BltGitError.protocolViolation("bltgit does not accept ref deletion over push")
        }

        // The client states what it believes the ref is at. If that does not
        // match, the ref moved since the advertisement and the push is stale.
        let believedOld = update.isCreate ? nil : update.oldHash
        guard believedOld == current else {
            throw BltGitError.protocolViolation(
                "stale: \(update.refName) is at \(current.map { String($0.prefix(8)) } ?? "nothing")")
        }

        guard try repo.isFastForward(branch: update.refName, to: update.newHash) else {
            throw BltGitError.nonFastForward(branch: update.refName)
        }
        try repo.updateRef(name: update.refName, hash: update.newHash)
    }

    // MARK: - Helpers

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

    private func transfer(send pack: Data) async throws {
        let reporter = showsProgress ? ProgressReporter(totalBytes: pack.count) : nil
        defer { reporter?.finish() }
        try await ChunkedTransfer(
            stream: stream,
            resumeStore: resumeStore,
            onProgress: Self.progressCallback(reporter),
            onNote: onNote
        ).send(data: pack)
    }

    private func transferReceive() async throws -> Data {
        let reporter = showsProgress ? ProgressReporter() : nil
        defer { reporter?.finish() }
        return try await ChunkedTransfer(
            stream: stream,
            resumeStore: resumeStore,
            onProgress: Self.progressCallback(reporter),
            onNote: onNote
        ).receive()
    }

    private static func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    /// Renders an error as a single-line reason for a push status report.
    private static func reportReason(_ error: Error) -> String {
        let text = (error as? BltGitError)?.description ?? "\(error)"
        return text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
