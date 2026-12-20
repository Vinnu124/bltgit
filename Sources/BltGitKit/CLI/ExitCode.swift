import Foundation

/// Process exit codes, so a script wrapping bltgit can tell failures apart.
///
/// The first version exited 1 for everything that threw and 0 for everything
/// else — including "device not found" and "pairing failed", which it reported
/// by printing a line and returning normally.
public enum ExitCode {
    public static let success: Int32 = 0
    /// Something went wrong that does not fit a more specific code.
    public static let failure: Int32 = 1
    /// The command line was wrong.
    public static let usage: Int32 = 2
    /// Bluetooth is off, unauthorized, or missing.
    public static let bluetoothUnavailable: Int32 = 3
    /// No such device is in range.
    public static let deviceNotFound: Int32 = 4
    /// Could not connect, or the connection dropped.
    public static let connectionFailed: Int32 = 5
    /// Pairing was refused, or authentication failed.
    public static let pairingFailed: Int32 = 6
    /// The peer is not speaking a protocol we understand.
    public static let protocolError: Int32 = 7
    /// A git operation failed, or the repository is in the wrong state.
    public static let repositoryError: Int32 = 8
    /// The operation was refused to avoid losing work.
    public static let wouldLoseWork: Int32 = 9

    /// The exit code that best describes `error`.
    public static func of(_ error: Error) -> Int32 {
        if let error = error as? BltGitError {
            switch error {
            case .bluetoothPoweredOff, .bluetoothUnauthorized,
                 .bluetoothUnsupported, .bluetoothUnavailable:
                return bluetoothUnavailable
            case .deviceNotFound, .notPaired:
                return deviceNotFound
            case .connectionTimedOut, .connectionFailed, .channelUnavailable:
                return connectionFailed
            case .pairingRejected, .pairingIncorrectPIN, .pairingAuthenticationFailed:
                return pairingFailed
            case .protocolViolation, .incompatibleProtocol, .transferFailed:
                return protocolError
            case .notAGitRepository, .gitCommandFailed, .gitUnavailable:
                return repositoryError
            case .workingTreeDirty, .nonFastForward, .targetDirectoryNotEmpty:
                return wouldLoseWork
            }
        }
        if error is StreamError { return connectionFailed }
        if error is CommandParser.ParseError { return usage }
        return failure
    }
}
