import Foundation

/// The bltgit session protocol: the vocabulary both peers must agree on.
///
/// ## Shape of a session
///
/// ```text
/// server -> client   <hash> <ref>\0<capabilities>\n   ref advertisement
///                    <hash> <ref>\n                   (one per ref)
///                    0000                             end of advertisement
///
/// client -> server   bltgit-request <op> <version>\n  what the client wants
///                    <operation arguments>\n          (zero or more)
///                    0000                             end of request
/// ```
///
/// and then, depending on `op`:
///
/// - `refs`  — nothing further. Used by `status`, which compares refs only.
/// - `log`   — server sends display lines as pkt-lines, then a flush.
/// - `fetch` — client sends `have <hash>` lines then `done`; server replies
///             `NAK` and streams a packfile via ``ChunkedTransfer``.
/// - `push`  — client streams a packfile via ``ChunkedTransfer``; server replies
///             with a status report as pkt-lines, then a flush.
///
/// ## Why a request verb
///
/// The first version of this protocol inferred the operation from the shape of
/// the incoming line: a push was anything at least 82 characters long that
/// contained the substring `refs/`. That is ambiguous — the length depended on
/// the branch name and on which capability string the client happened to send —
/// and it gave the server no way to reject a peer that was speaking a different
/// version of the protocol. The verb is explicit and carries a version, so a
/// mismatch is an error message instead of a corrupted stream.
public enum WireProtocol {

    /// Bumped on any incompatible change to the framing or vocabulary.
    public static let version: UInt16 = 2

    /// Prefix of the client's request line.
    public static let requestPrefix = "bltgit-request"

    /// What a client is asking the server to do.
    public enum Operation: String, CaseIterable, Sendable {
        /// Advertise refs and stop. Transfers no object data.
        case refs
        /// Send recent commit history as display text.
        case log
        /// Negotiate and send a packfile.
        case fetch
        /// Receive a packfile and update refs.
        case push
    }

    /// One ref update requested by a pushing client.
    public struct RefUpdate: Equatable, Sendable {
        public let oldHash: String
        public let newHash: String
        public let refName: String

        public init(oldHash: String, newHash: String, refName: String) {
            self.oldHash = oldHash
            self.newHash = newHash
            self.refName = refName
        }

        /// True when the update deletes the ref.
        public var isDelete: Bool { !GitNames.isNonZeroHash(newHash) }
        /// True when the update creates a ref that did not exist.
        public var isCreate: Bool { !GitNames.isNonZeroHash(oldHash) }
    }

    /// Capabilities advertised by the server. Informational: bltgit talks only
    /// to bltgit, and compatibility is decided by the version in the request.
    public static let capabilities = "agent=bltgit/\(VersionInfo.version) bltgit-protocol=\(version)"

    /// The advertisement line used when a repository has no refs at all.
    public static let noRefsLine =
        "\(GitNames.zeroHash) capabilities^{}\0\(capabilities)\n"

    /// Key used in the advertisement to tell the client which branch HEAD is on.
    public static let symrefKey = "symref=HEAD:"

    // MARK: - Request line

    /// Formats the client's request line.
    public static func requestLine(_ operation: Operation) -> String {
        "\(requestPrefix) \(operation.rawValue) \(version)\n"
    }

    /// Parses a request line.
    ///
    /// - Throws: ``BltGitError/incompatibleProtocol(peer:ours:)`` if the peer
    ///   announces a different protocol version, and
    ///   ``BltGitError/protocolViolation(_:)`` if the line is not a request at all.
    public static func parseRequestLine(_ line: String) throws -> Operation {
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
            .map(String.init)

        guard fields.count >= 3, fields[0] == requestPrefix else {
            throw BltGitError.protocolViolation(
                "expected a \(requestPrefix) line, got \"\(GitNames.truncatedForLog(line))\"")
        }
        guard let peerVersion = UInt16(fields[2]) else {
            throw BltGitError.protocolViolation(
                "unreadable protocol version \"\(GitNames.truncatedForLog(fields[2], limit: 16))\"")
        }
        guard peerVersion == version else {
            throw BltGitError.incompatibleProtocol(peer: peerVersion, ours: version)
        }
        guard let operation = Operation(rawValue: fields[1]) else {
            throw BltGitError.protocolViolation(
                "unknown operation \"\(GitNames.truncatedForLog(fields[1], limit: 16))\"")
        }
        return operation
    }

    // MARK: - Advertisement

    /// Builds the server's ref advertisement lines, in a deterministic order.
    ///
    /// - Parameter headRef: the branch HEAD points at, announced as
    ///   `symref=HEAD:<ref>` so the client knows which branch to check out. The
    ///   first version had no such field, so a cloning client picked the branch
    ///   with `serverRefs.keys.first(where:)` — an arbitrary element of a
    ///   `Dictionary`, which meant cloning a repository with several branches
    ///   checked out a different one depending on the hash seed of the run.
    public static func advertisementLines(refs: [String: String], headRef: String?) -> [String] {
        guard !refs.isEmpty else { return [noRefsLine] }

        var capabilityString = capabilities
        if let headRef, GitNames.isValidRefName(headRef) {
            capabilityString += " \(symrefKey)\(headRef)"
        }

        // Sorted so the advertisement is byte-identical for identical state,
        // which makes it reproducible in tests and in logs.
        return refs.keys.sorted().enumerated().map { index, name in
            let suffix = index == 0 ? "\0\(capabilityString)" : ""
            return "\(refs[name]!) \(name)\(suffix)\n"
        }
    }

    /// One parsed advertisement.
    public struct Advertisement: Equatable, Sendable {
        /// Branches and tags the peer holds.
        public var refs: [String: String] = [:]
        /// The branch the peer's HEAD is on, if it said.
        public var headRef: String?
    }

    /// Parses one advertisement line into the accumulating ``Advertisement``.
    public static func parseAdvertisementLine(_ line: String, into advertisement: inout Advertisement) {
        let body = line.trimmingCharacters(in: .newlines)
        let segments = body.components(separatedBy: "\0")
        guard let refPart = segments.first else { return }

        if segments.count > 1 {
            // Capabilities ride on the first line, after a NUL.
            let capabilityFields = segments[1].split(separator: " ").map(String.init)
            for field in capabilityFields where field.hasPrefix(symrefKey) {
                let target = String(field.dropFirst(symrefKey.count))
                if GitNames.isValidRefName(target) { advertisement.headRef = target }
            }
        }

        let fields = refPart.split(separator: " ", maxSplits: 1).map(String.init)
        guard fields.count == 2 else { return }
        let hash = fields[0]
        let name = fields[1].trimmingCharacters(in: .whitespaces)

        // The placeholder line a repository with no refs sends.
        guard name != "capabilities^{}" else { return }
        guard GitNames.isValidHash(hash), GitNames.isTransferableRef(name) else { return }
        advertisement.refs[name] = hash
    }
}

/// The version of bltgit itself.
public enum VersionInfo {
    public static let version = "1.0.0"
}
