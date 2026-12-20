import Foundation
import CoreBluetooth

/// Bridges a CoreBluetooth L2CAP channel's `InputStream`/`OutputStream` pair
/// into the async ``DataStream`` interface.
///
/// ## Design
///
/// - All mutable state is guarded by `lock.withLock { }`. Using `withLock`
///   rather than bare `lock()`/`unlock()` lets the Swift 6 concurrency checker
///   prove the lock is never held across an `await`.
/// - Readers and writers park on a continuation rather than polling. The
///   stream delegate resumes them when bytes arrive or space frees up.
/// - Every wait has a deadline. ``StreamError/timeout`` existed in the first
///   version but was never thrown anywhere: a peer that stopped responding
///   mid-session left the command hung forever with no way out but Ctrl-C.
/// - At most one concurrent reader and one concurrent writer are supported,
///   which is all the sequential bltgit protocol needs.
public final class StreamBridge: NSObject, StreamDelegate, DataStream, @unchecked Sendable {

    /// How long a read waits for bytes before giving up.
    ///
    /// Generous because the peer may be running `git pack-objects` over a large
    /// repository between two protocol messages, which takes real time.
    public static let defaultReadTimeout: TimeInterval = 120

    /// How long a write waits for the transport to accept bytes.
    public static let defaultWriteTimeout: TimeInterval = 60

    /// Cap on buffered-but-unread bytes, so a fast peer cannot grow our heap
    /// without bound while the consumer is busy.
    public static let maxBufferBytes = 8 * 1024 * 1024

    private let channel: CBL2CAPChannel?
    private let inputStream: InputStream
    private let outputStream: OutputStream
    private let readTimeout: TimeInterval
    private let writeTimeout: TimeInterval

    /// Which parked task a wake-up is for.
    private enum Slot { case read, write }

    // Guarded by `lock`.
    private let lock = NSLock()
    private var buffer = Data()
    private var isClosed = false
    private var readContinuation: CheckedContinuation<Void, Never>?
    private var writeContinuation: CheckedContinuation<Void, Never>?

    public init(inputStream: InputStream,
                outputStream: OutputStream,
                channel: CBL2CAPChannel? = nil,
                readTimeout: TimeInterval = StreamBridge.defaultReadTimeout,
                writeTimeout: TimeInterval = StreamBridge.defaultWriteTimeout) {
        self.inputStream = inputStream
        self.outputStream = outputStream
        self.channel = channel
        self.readTimeout = readTimeout
        self.writeTimeout = writeTimeout
        super.init()
        inputStream.delegate = self
        outputStream.delegate = self
    }

    /// Schedules and opens both streams. Must be called before any I/O.
    ///
    /// - Parameter runLoop: where stream events are delivered. Defaults to the
    ///   main RunLoop, which is where CoreBluetooth delivers its callbacks and
    ///   which `main.swift` keeps turning. Injectable so the suite can drive a
    ///   real pair of bound streams on a RunLoop of its own, rather than leaving
    ///   this class — the actual production transport — untested.
    public func start(on runLoop: RunLoop = .main) {
        inputStream.schedule(in: runLoop, forMode: .default)
        outputStream.schedule(in: runLoop, forMode: .default)
        inputStream.open()
        outputStream.open()
    }

    public func close() {
        let parked: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !isClosed else { return [] }
            isClosed = true
            let waiters = [readContinuation, writeContinuation].compactMap { $0 }
            readContinuation = nil
            writeContinuation = nil
            return waiters
        }
        inputStream.close()
        outputStream.close()
        // Wake anyone parked so they observe isClosed and throw.
        parked.forEach { $0.resume() }
    }

    // MARK: - Reading

    public func read(count: Int) async throws -> Data {
        precondition(count >= 0, "read(count:) requires a non-negative count")
        if count == 0 { return Data() }
        guard count <= Self.maxBufferBytes else {
            throw StreamError.bufferOverflow
        }

        let deadline = Date().addingTimeInterval(readTimeout)

        while true {
            let ready: Data? = lock.withLock {
                guard buffer.count >= count else { return nil }
                let head = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                return head
            }
            if let ready { return ready }

            // Report closure only once the buffer cannot satisfy the read, so a
            // peer that wrote and then hung up still delivers its final bytes.
            if lock.withLock({ isClosed }) { throw StreamError.closed }

            try await awaitSignal(.read, deadline: deadline) {
                // Re-checked under the lock before parking, to close the
                // lost-wakeup window between the check above and registering.
                self.buffer.count >= count || self.isClosed
            }
        }
    }

    /// Returns whatever is buffered right now, without waiting.
    public func readAvailable() -> Data {
        lock.withLock {
            defer { buffer = Data() }
            return buffer
        }
    }

    // MARK: - Writing

    public func write(data: Data) async throws {
        guard !data.isEmpty else { return }
        let deadline = Date().addingTimeInterval(writeTimeout)
        var remaining = data

        while !remaining.isEmpty {
            if lock.withLock({ isClosed }) { throw StreamError.closed }

            var wrote = 0
            if outputStream.hasSpaceAvailable {
                wrote = remaining.withUnsafeBytes { raw -> Int in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return outputStream.write(base, maxLength: raw.count)
                }
                if wrote < 0 { throw StreamError.closed }
            }

            if wrote > 0 {
                remaining.removeFirst(wrote)
                continue
            }

            // No space right now. Park until the delegate reports some, rather
            // than sleeping 5 ms at a time as the first version did.
            //
            // The predicate deliberately tests only `isClosed`: `hasSpaceAvailable`
            // belongs to a stream scheduled on the main RunLoop, and the
            // predicate runs on a task-group thread. The loop re-tests it after
            // waking instead. `pollInterval` bounds each park so a wake-up that
            // arrives before we are parked cannot stall the write.
            do {
                try await awaitSignal(.write,
                                      deadline: deadline,
                                      pollInterval: 0.25) { self.isClosed }
            } catch StreamError.timeout {
                throw StreamError.writeTimeout
            }
        }
    }

    // MARK: - Parking

    /// Parks the calling task in `slot` until the delegate wakes it, `deadline`
    /// passes, or `isSatisfied` is already true.
    ///
    /// `isSatisfied` is always evaluated while holding `lock`.
    ///
    /// - Parameter pollInterval: caps the length of a single park, so the
    ///   caller re-tests its own condition periodically. `nil` parks until the
    ///   deadline.
    /// - Throws: ``StreamError/timeout`` if the deadline passes first.
    private func awaitSignal(_ slot: Slot,
                             deadline: Date,
                             pollInterval: TimeInterval? = nil,
                             isSatisfied: @escaping @Sendable () -> Bool) async throws {
        let untilDeadline = deadline.timeIntervalSinceNow
        guard untilDeadline > 0 else { throw StreamError.timeout }
        let remaining = pollInterval.map { min($0, untilDeadline) } ?? untilDeadline

        var woke = false

        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [weak self] in
                guard let self else { return true }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    var resumeNow = false
                    self.lock.withLock {
                        if isSatisfied() {
                            resumeNow = true
                        } else {
                            switch slot {
                            case .read:
                                precondition(self.readContinuation == nil,
                                             "StreamBridge supports a single concurrent reader")
                                self.readContinuation = cont
                            case .write:
                                precondition(self.writeContinuation == nil,
                                             "StreamBridge supports a single concurrent writer")
                                self.writeContinuation = cont
                            }
                        }
                    }
                    if resumeNow { cont.resume() }
                }
                return false
            }

            group.addTask { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return false }
                // Release the parked task so the group can finish.
                self?.wake(slot)
                return true
            }

            // Whichever task finishes first decides the outcome; the timer task
            // always wakes the parked one, so both terminate.
            if let first = await group.next() { woke = first }
            group.cancelAll()
            await group.waitForAll()
        }

        // Only a park that ran out of time *and* left the condition unmet is a
        // timeout. When `pollInterval` shortened the park, the caller loops and
        // comes back, so the hard deadline is what finally ends the wait.
        let satisfied = lock.withLock { isSatisfied() }
        if woke && !satisfied && Date() >= deadline { throw StreamError.timeout }
    }

    /// Resumes whatever is parked in `slot`, if anything.
    private func wake(_ slot: Slot) {
        let parked: CheckedContinuation<Void, Never>? = lock.withLock {
            switch slot {
            case .read:
                defer { readContinuation = nil }
                return readContinuation
            case .write:
                defer { writeContinuation = nil }
                return writeContinuation
            }
        }
        parked?.resume()
    }

    // MARK: - StreamDelegate

    public func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable where aStream === inputStream:
            drainInputStream()
        case .hasSpaceAvailable where aStream === outputStream:
            wake(.write)
        case .endEncountered, .errorOccurred:
            close()
        default:
            break
        }
    }

    // MARK: - Private

    /// Moves everything available on the input stream into `buffer` and wakes a
    /// parked reader. Runs synchronously on the main RunLoop.
    private func drainInputStream() {
        let chunkSize = 16 * 1024
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        while inputStream.hasBytesAvailable {
            let n = inputStream.read(&scratch, maxLength: chunkSize)
            guard n > 0 else { break }

            let overflowed: Bool = lock.withLock {
                guard buffer.count + n <= Self.maxBufferBytes else { return true }
                buffer.append(contentsOf: scratch[0..<n])
                return false
            }

            if overflowed {
                // Past the cap the only safe move is to tear the session down;
                // there is no back-pressure channel in L2CAP to apply instead.
                close()
                return
            }
        }
        wake(.read)
    }
}
