import Foundation

/// An in-process ``DataStream`` used to run both ends of the bltgit protocol
/// inside a single process.
///
/// `InMemoryStream.makePair()` returns two endpoints wired back to back: bytes
/// written to one appear in the other's receive buffer, in order. This is the
/// substitute for a real L2CAP channel, and it lets the test suite run a real
/// ``GitServer`` against a real ``GitClient`` over two real git repositories —
/// the "two Macs in a room" scenario, minus the Macs.
///
/// It also supports deliberate faults (``failAfterWriting(bytes:)``) so the
/// resume path can be tested by severing the link mid-transfer.
public final class InMemoryStream: DataStream, @unchecked Sendable {

    /// Shared, lock-protected state of one direction of the link.
    private final class Pipe: @unchecked Sendable {
        let lock = NSLock()
        var buffer = Data()
        var closed = false
        var waiter: CheckedContinuation<Void, Never>?

        /// Total bytes ever written into this pipe.
        var bytesWritten = 0
        /// When set, the pipe refuses further writes once `bytesWritten`
        /// reaches this value, mimicking a link that drops mid-transfer.
        var failAfter: Int?
    }

    /// Bytes this endpoint reads from.
    private let inbound: Pipe
    /// Bytes this endpoint writes to.
    private let outbound: Pipe

    private let label: String

    private init(inbound: Pipe, outbound: Pipe, label: String) {
        self.inbound = inbound
        self.outbound = outbound
        self.label = label
    }

    /// Creates two endpoints connected to each other.
    public static func makePair() -> (client: InMemoryStream, server: InMemoryStream) {
        let clientToServer = Pipe()
        let serverToClient = Pipe()
        return (
            client: InMemoryStream(inbound: serverToClient, outbound: clientToServer, label: "client"),
            server: InMemoryStream(inbound: clientToServer, outbound: serverToClient, label: "server")
        )
    }

    // MARK: - Fault injection

    /// Severs this endpoint's outgoing direction once `bytes` total bytes have
    /// been written to it. Further writes throw ``StreamError/closed``.
    public func failAfterWriting(bytes: Int) {
        outbound.lock.withLock { outbound.failAfter = bytes }
    }

    /// Total bytes this endpoint has written.
    public var bytesWritten: Int {
        outbound.lock.withLock { outbound.bytesWritten }
    }

    // MARK: - DataStream

    public func read(count: Int) async throws -> Data {
        precondition(count >= 0, "read(count:) requires a non-negative count")
        if count == 0 { return Data() }

        while true {
            let outcome: Result<Data, StreamError>? = inbound.lock.withLock {
                if inbound.buffer.count >= count {
                    let head = Data(inbound.buffer.prefix(count))
                    inbound.buffer.removeFirst(count)
                    return .success(head)
                }
                // Only report closure once the buffer is drained, so a peer that
                // writes then immediately closes still delivers its bytes.
                if inbound.closed { return .failure(.closed) }
                return nil
            }

            switch outcome {
            case .success(let data): return data
            case .failure(let error): throw error
            case nil: break
            }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                var resumeNow = false
                inbound.lock.withLock {
                    // Re-check under the lock: data may have landed between the
                    // check above and registering as a waiter.
                    if inbound.buffer.count >= count || inbound.closed {
                        resumeNow = true
                    } else {
                        precondition(inbound.waiter == nil,
                                     "InMemoryStream supports a single concurrent reader")
                        inbound.waiter = cont
                    }
                }
                if resumeNow { cont.resume() }
            }
        }
    }

    public func write(data: Data) async throws {
        if data.isEmpty { return }

        let waiter: CheckedContinuation<Void, Never>? = try outbound.lock.withLock {
            if outbound.closed { throw StreamError.closed }
            if let limit = outbound.failAfter, outbound.bytesWritten + data.count > limit {
                // Deliver the bytes that fit under the limit, then sever the link
                // the way a dropped Bluetooth connection would.
                let room = max(0, limit - outbound.bytesWritten)
                if room > 0 {
                    outbound.buffer.append(data.prefix(room))
                    outbound.bytesWritten += room
                }
                outbound.closed = true
                let w = outbound.waiter
                outbound.waiter = nil
                w?.resume()
                throw StreamError.closed
            }
            outbound.buffer.append(data)
            outbound.bytesWritten += data.count
            let w = outbound.waiter
            outbound.waiter = nil
            return w
        }
        waiter?.resume()

        // Yield so a reader parked on the other endpoint gets a chance to run
        // before this task writes again. Keeps lock-step protocols responsive.
        await Task.yield()
    }

    public func close() {
        for pipe in [inbound, outbound] {
            let waiter: CheckedContinuation<Void, Never>? = pipe.lock.withLock {
                pipe.closed = true
                let w = pipe.waiter
                pipe.waiter = nil
                return w
            }
            waiter?.resume()
        }
    }
}
