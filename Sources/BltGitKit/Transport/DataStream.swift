import Foundation

/// Errors raised by a ``DataStream``.
public enum StreamError: Error, Equatable, CustomStringConvertible {
    /// No bytes arrived within the stream's read deadline.
    case timeout
    /// The peer closed the connection, or it was torn down locally.
    case closed
    /// The peer sent more unread data than the inbound buffer allows.
    case bufferOverflow
    /// A write could not be completed before the write deadline.
    case writeTimeout

    public var description: String {
        switch self {
        case .timeout:        return "timed out waiting for data from the peer"
        case .closed:         return "the connection was closed"
        case .bufferOverflow: return "the peer sent more data than the receive buffer allows"
        case .writeTimeout:   return "timed out writing to the peer"
        }
    }
}

/// A bidirectional, ordered byte stream between two bltgit peers.
///
/// Over Bluetooth this is backed by a CoreBluetooth L2CAP channel
/// (``StreamBridge``). Tests substitute ``InMemoryStream``, which connects two
/// peers inside one process, so the entire wire protocol can be exercised
/// without any Bluetooth hardware.
///
/// Conformers must support a single concurrent reader and a single concurrent
/// writer; the bltgit protocol is strictly sequential on each side.
public protocol DataStream: AnyObject, Sendable {
    /// Reads exactly `count` bytes, suspending until they arrive.
    ///
    /// - Throws: ``StreamError/closed`` if the peer hangs up before `count`
    ///   bytes arrive, or ``StreamError/timeout`` if the stream's read deadline
    ///   elapses with no progress.
    func read(count: Int) async throws -> Data

    /// Writes all of `data`, suspending until it has been handed to the transport.
    func write(data: Data) async throws

    /// Tears the stream down. Idempotent, and safe to call from any task.
    func close()
}
