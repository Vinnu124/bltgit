import Foundation

/// Validation for the two kinds of string bltgit accepts from a peer and then
/// hands to `git`: object IDs and ref names.
///
/// This is a security boundary, not a nicety. Every object ID and ref name in a
/// session arrives over the air from the other device, and ends up in an
/// argument vector for `git update-ref`, `git cat-file`, `git merge-base` and
/// friends. Without validation a peer can advertise a ref called `--help`, or
/// an object ID of `--upload-pack=...`, and have it parsed as an option rather
/// than as data. `Process` does not use a shell, so this is argument injection
/// rather than command injection, but it is still a peer controlling the flags
/// of a local `git` invocation.
public enum GitNames {

    /// Length of a SHA-1 object ID in hex, and of a SHA-256 one.
    private static let validHashLengths: Set<Int> = [40, 64]

    /// The all-zero object ID, which git uses to mean "no such object".
    /// Spelled at SHA-1 width because that is what bltgit's wire format uses.
    public static let zeroHash = String(repeating: "0", count: 40)

    /// True if `hash` is a plausible git object ID: 40 or 64 lowercase hex digits.
    ///
    /// Uppercase is rejected rather than normalised. Git writes object IDs in
    /// lowercase everywhere, so an uppercase one means the peer is not speaking
    /// the protocol we expect, and quietly repairing its input hides that.
    public static func isValidHash(_ hash: String) -> Bool {
        guard validHashLengths.contains(hash.count) else { return false }
        return hash.allSatisfy { $0.isHexDigitLowercase }
    }

    /// True if `hash` is a valid object ID that refers to an actual object
    /// (i.e. valid and not all zeroes).
    public static func isNonZeroHash(_ hash: String) -> Bool {
        isValidHash(hash) && hash.contains(where: { $0 != "0" })
    }

    /// True if `name` is a ref name bltgit is willing to read or write.
    ///
    /// Deliberately stricter than `git check-ref-format`: bltgit only ever
    /// transfers branches and tags, so the name must be fully qualified under
    /// `refs/`, which also rules out anything that could be read as an option.
    public static func isValidRefName(_ name: String) -> Bool {
        guard name.hasPrefix("refs/"), name.count <= 512 else { return false }

        // git check-ref-format rules that matter here.
        if name.hasSuffix("/") || name.hasSuffix(".") || name.hasSuffix(".lock") { return false }
        if name.contains("..") || name.contains("//") || name.contains("@{") { return false }

        let components = name.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, components.allSatisfy({ !$0.isEmpty }) else { return false }
        // A path component may not begin with a dot or end in .lock.
        for component in components {
            if component.hasPrefix(".") || component.hasSuffix(".lock") { return false }
        }

        let forbidden: Set<Character> = [" ", "~", "^", ":", "?", "*", "[", "\\", "\u{7F}"]
        return name.allSatisfy { character in
            guard !forbidden.contains(character) else { return false }
            // Control characters, and anything non-ASCII, are out.
            guard let ascii = character.asciiValue else { return false }
            return ascii > 0x20
        }
    }

    /// True if `name` is a ref bltgit transfers between peers: a branch or a tag.
    ///
    /// Remote-tracking refs are excluded on purpose. They describe what *this*
    /// device last saw on some *other* device, so advertising them to a peer —
    /// which the original code did — makes the peer overwrite its own tracking
    /// refs with ours, and `bltgit status` then reports nonsense.
    public static func isTransferableRef(_ name: String) -> Bool {
        isValidRefName(name) && (name.hasPrefix("refs/heads/") || name.hasPrefix("refs/tags/"))
    }

    /// Strips the `refs/heads/` prefix from a branch ref, if present.
    public static func shortBranchName(_ refName: String) -> String {
        guard refName.hasPrefix("refs/heads/") else { return refName }
        return String(refName.dropFirst("refs/heads/".count))
    }

    /// Validates an object ID, throwing a descriptive error if the peer sent junk.
    public static func requireHash(_ hash: String, context: String) throws -> String {
        guard isValidHash(hash) else {
            throw BltGitError.protocolViolation(
                "\(context): \"\(truncatedForLog(hash))\" is not a git object ID")
        }
        return hash
    }

    /// Validates a ref name, throwing a descriptive error if the peer sent junk.
    public static func requireRefName(_ name: String, context: String) throws -> String {
        guard isValidRefName(name) else {
            throw BltGitError.protocolViolation(
                "\(context): \"\(truncatedForLog(name))\" is not an acceptable ref name")
        }
        return name
    }

    /// Clamps peer-supplied text before it reaches a log line, so a hostile peer
    /// cannot flood the terminal or smuggle escape sequences into it.
    public static func truncatedForLog(_ string: String, limit: Int = 64) -> String {
        let sanitised = String(string.prefix(limit)).map { character -> String in
            guard let ascii = character.asciiValue, ascii >= 0x20, ascii != 0x7F else {
                return "?"
            }
            return String(character)
        }.joined()
        return string.count > limit ? sanitised + "…" : sanitised
    }
}

private extension Character {
    /// Hex digit, lowercase only — `Character.isHexDigit` also accepts A-F and
    /// various Unicode digits, neither of which git emits.
    var isHexDigitLowercase: Bool {
        ("0"..."9").contains(self) || ("a"..."f").contains(self)
    }
}
