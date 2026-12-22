import Foundation
import Testing
@testable import BltGitKit

/// A thread running a RunLoop, so stream events have somewhere to be delivered.
///
/// On a Mac, `StreamBridge` is scheduled on the main RunLoop, which `main.swift`
/// keeps turning for the life of the process. A test does not run on the main
/// thread and nothing is turning that RunLoop, so the suite gives the streams a
/// RunLoop of their own.
final class RunLoopThread: @unchecked Sendable {

    /// State shared with the thread that owns the RunLoop.
    private final class Shared: @unchecked Sendable {
        let lock = NSLock()
        var loop: RunLoop?
        var keepRunning = true
    }

    private let shared = Shared()

    init() {
        let shared = self.shared
        let ready = DispatchSemaphore(value: 0)

        let thread = Thread {
            shared.lock.withLock { shared.loop = RunLoop.current }
            ready.signal()
            // Spin in short slices so the loop both services stream events and
            // notices `keepRunning` going false.
            while shared.lock.withLock({ shared.keepRunning }) {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        thread.name = "bltgit.test.runloop"
        thread.start()
        ready.wait()
    }

    var loop: RunLoop {
        shared.lock.withLock { shared.loop } ?? .current
    }

    func stop() {
        shared.lock.withLock { shared.keepRunning = false }
    }

    deinit { stop() }
}

@Suite("Stream bridge (the production transport)")
struct StreamBridgeTests {

    /// A real, connected pair of Foundation streams.
    private func makeBoundStreams() -> (read: InputStream, write: OutputStream) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 64 * 1024,
                               inputStream: &input,
                               outputStream: &output)
        return (input!, output!)
    }

    @Test("Bytes written to the underlying stream are read back through the bridge")
    func readsThroughRealStreams() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        // Writing through the bridge and reading back through the same bridge
        // works because the two halves are bound to each other.
        try await bridge.write(data: Data("hello bltgit".utf8))
        let received = try await bridge.read(count: 12)
        #expect(String(decoding: received, as: UTF8.self) == "hello bltgit")
    }

    @Test("A read is satisfied piece by piece as bytes arrive")
    func readsAcrossSeveralWrites() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        // The reader parks until all ten bytes are in, rather than returning a
        // short read, which the pkt-line layer depends on.
        let reader = Task { try await bridge.read(count: 10) }
        for chunk in [Data([1, 2, 3]), Data([4, 5]), Data([6, 7, 8, 9, 10])] {
            try await bridge.write(data: chunk)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(try await reader.value == Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]))
    }

    @Test("A payload larger than the transport buffer still round-trips")
    func handlesLargePayload() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        // Bigger than the 64 KB bound-stream buffer, so the write has to block
        // and wait for space — the path that used to sleep 5 ms at a time.
        let payload = Data((0..<200_000).map { UInt8($0 % 251) })
        let reader = Task { try await bridge.read(count: payload.count) }
        try await bridge.write(data: payload)
        #expect(try await reader.value == payload)
    }

    @Test("A read that nothing answers times out instead of hanging forever")
    func readTimesOut() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        // `StreamError.timeout` existed in the first version but was never
        // thrown anywhere: a peer that stopped responding mid-session left the
        // command hung with no way out but Ctrl-C.
        let bridge = StreamBridge(inputStream: pair.read,
                                  outputStream: pair.write,
                                  readTimeout: 0.3)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        let started = Date()
        await #expect(throws: StreamError.timeout) {
            _ = try await bridge.read(count: 1)
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed >= 0.25, "it should have waited out the deadline")
        #expect(elapsed < 5.0, "it should not have waited much longer than that")
    }

    @Test("Closing wakes a parked reader rather than leaving it stuck")
    func closeWakesReader() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)

        let reader = Task { try await bridge.read(count: 100) }
        try await Task.sleep(nanoseconds: 50_000_000)
        bridge.close()

        await #expect(throws: StreamError.self) { _ = try await reader.value }
    }

    @Test("Writing to a closed bridge reports closure")
    func writeAfterCloseFails() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        bridge.close()

        await #expect(throws: StreamError.closed) {
            try await bridge.write(data: Data([1]))
        }
    }

    @Test("Closing twice is harmless")
    func closeIsIdempotent() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        bridge.close()
        bridge.close()
        #expect(Bool(true), "a second close must not trap on a resumed continuation")
    }

    @Test("A read of zero bytes returns immediately")
    func zeroLengthRead() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        #expect(try await bridge.read(count: 0) == Data())
    }

    @Test("A read larger than the receive buffer cap is refused up front")
    func refusesReadBeyondBufferCap() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        // Such a read could never be satisfied, because the buffer would hit its
        // cap first — so it is an error rather than a wait that never ends.
        await #expect(throws: StreamError.bufferOverflow) {
            _ = try await bridge.read(count: StreamBridge.maxBufferBytes + 1)
        }
    }

    @Test("The real pkt-line and chunked layers work over the real transport")
    func protocolLayersWorkOverRealStreams() async throws {
        let loopThread = RunLoopThread()
        defer { loopThread.stop() }

        let pair = makeBoundStreams()
        let bridge = StreamBridge(inputStream: pair.read, outputStream: pair.write)
        bridge.start(on: loopThread.loop)
        defer { bridge.close() }

        // The in-process transport is what most tests use; this confirms the
        // framing behaves the same over Foundation streams, which is what a
        // CoreBluetooth L2CAP channel hands us.
        try await bridge.write(data: try PktLine.encode("want abcdef\n"))
        try await bridge.write(data: PktLine.flush)

        let line = try #require(try await PktLine.decodeFrom(stream: bridge))
        #expect(String(decoding: line, as: UTF8.self) == "want abcdef\n")
        #expect(try await PktLine.decodeFrom(stream: bridge) == nil)
    }
}
