import Foundation

/// Everything bltgit can fail with.
///
/// Replaces the `NSError(domain: "bltgit", code: 11, ...)` calls the code used
/// to raise: those were indistinguishable at a call site, so nothing could
/// react to a specific failure, and `print("Failed: \(error)")` rendered them
/// as a wall of `userInfo` noise.
public enum BltGitError: Error, Equatable, CustomStringConvertible {

    // MARK: Bluetooth

    case bluetoothPoweredOff
    case bluetoothUnauthorized
    case bluetoothUnsupported
    /// Bluetooth never reached a usable state before we gave up waiting.
    case bluetoothUnavailable(state: String)
    case deviceNotFound(name: String)
    /// Named in a command that works off the pairing list, but not on it.
    case notPaired(name: String)
    case connectionTimedOut(name: String)
    case connectionFailed(reason: String)
    /// The peer advertised the service but not a usable L2CAP channel.
    case channelUnavailable(reason: String)

    // MARK: Pairing

    case pairingRejected
    case pairingIncorrectPIN
    /// The peer failed to prove it holds the secret agreed at pairing time.
    case pairingAuthenticationFailed

    // MARK: Protocol

    /// The peer sent something that does not parse as the bltgit protocol.
    case protocolViolation(String)
    /// The peer speaks a version of the protocol this build cannot talk to.
    case incompatibleProtocol(peer: UInt16, ours: UInt16)
    case transferFailed(String)

    // MARK: Repository

    case notAGitRepository(path: String)
    case gitCommandFailed(command: String, status: Int32, message: String)
    case gitUnavailable(path: String)
    case workingTreeDirty(path: String)
    case nonFastForward(branch: String)
    case targetDirectoryNotEmpty(path: String)

    public var description: String {
        switch self {
        case .bluetoothPoweredOff:
            return "Bluetooth is turned off. Turn it on and try again."
        case .bluetoothUnauthorized:
            return """
                bltgit is not authorized to use Bluetooth. Grant access in \
                System Settings → Privacy & Security → Bluetooth.
                """
        case .bluetoothUnsupported:
            return "This machine has no Bluetooth LE support."
        case .bluetoothUnavailable(let state):
            return "Bluetooth did not become available (state: \(state))."
        case .deviceNotFound(let name):
            return "No device named \"\(name)\" is nearby. Is 'bltgit serve' running on it?"
        case .notPaired(let name):
            return "No paired device named \"\(name)\". Run 'bltgit devices' to see the list."
        case .connectionTimedOut(let name):
            return "Timed out connecting to \"\(name)\"."
        case .connectionFailed(let reason):
            return "Connection failed: \(reason)"
        case .channelUnavailable(let reason):
            return "Could not open an L2CAP channel: \(reason)"

        case .pairingRejected:
            return "Pairing was rejected."
        case .pairingIncorrectPIN:
            return "Incorrect PIN."
        case .pairingAuthenticationFailed:
            return """
                The device could not prove it is the one you paired with. Its \
                identity may have changed, or something is impersonating it. \
                Run 'bltgit unpair' for it to pair again from scratch.
                """

        case .protocolViolation(let detail):
            return "The peer sent an invalid message: \(detail)"
        case .incompatibleProtocol(let peer, let ours):
            return """
                The peer speaks bltgit protocol v\(peer) but this build speaks \
                v\(ours). Update bltgit on both machines.
                """
        case .transferFailed(let detail):
            return "Transfer failed: \(detail)"

        case .notAGitRepository(let path):
            return "Not a git repository: \(path)"
        case .gitCommandFailed(let command, let status, let message):
            let detail = message.isEmpty ? "" : ": \(message)"
            return "git \(command) failed (exit \(status))\(detail)"
        case .gitUnavailable(let path):
            return "Could not run git at \(path). Install the Xcode command line tools."
        case .workingTreeDirty(let path):
            return """
                The working tree at \(path) has uncommitted changes. Commit or \
                stash them first — bltgit will not overwrite them.
                """
        case .nonFastForward(let branch):
            return """
                \(branch) has local commits the peer does not have, so pulling \
                would discard them. Fetch and merge instead: \
                'bltgit fetch <device>' then 'git merge refs/remotes/bltgit/\(GitNames.shortBranchName(branch))'.
                """
        case .targetDirectoryNotEmpty(let path):
            return "\(path) already exists and is not empty."
        }
    }
}

extension BltGitError: LocalizedError {
    public var errorDescription: String? { description }
}
