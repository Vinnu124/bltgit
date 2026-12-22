import Foundation
import Testing
@testable import BltGitKit

// MARK: - pkt-line framing

@Suite("pkt-line framing")
struct PktLineTests {

    @Test("A packet round-trips through encode and decode")
    func roundTrip() async throws {
        let (a, b) = InMemoryStream.makePair()
        try await a.write(data: try PktLine.encode("want abc\n"))
        let decoded = try await PktLine.decodeFrom(stream: b)
        #expect(decoded.map { String(decoding: $0, as: UTF8.self) } == "want abc\n")
    }

    @Test("A flush packet decodes as nil")
    func flushDecodesAsNil() async throws {
        let (a, b) = InMemoryStream.makePair()
        try await a.write(data: PktLine.flush)
        #expect(try await PktLine.decodeFrom(stream: b) == nil)
    }

    @Test("The length prefix counts itself")
    func lengthPrefixIncludesItself() throws {
        let encoded = try PktLine.encode("abc")
        #expect(String(decoding: encoded.prefix(4), as: UTF8.self) == "0007")
        #expect(encoded.count == 7)
    }

    @Test("An oversized payload is rejected instead of silently misframed")
    func rejectsOversizedPayload() throws {
        // `String(format: "%04x", length)` produces five hex digits past 65535,
        // which shifts every following packet on the connection by a byte. The
        // first version had no bound at all.
        let tooBig = Data(repeating: 0x41, count: PktLine.maxPayloadLength + 1)
        #expect(throws: BltGitError.self) { try PktLine.encode(tooBig) }

        let largestAllowed = Data(repeating: 0x41, count: PktLine.maxPayloadLength)
        let encoded = try PktLine.encode(largestAllowed)
        #expect(String(decoding: encoded.prefix(4), as: UTF8.self) == "ffff")
    }

    @Test("Long text is split across packets rather than dropped")
    func chunksLongText() async throws {
        let long = String(repeating: "x", count: PktLine.maxPayloadLength + 500)
        let packets = PktLine.encodeChunked(long)
        #expect(packets.count == 2)

        let (a, b) = InMemoryStream.makePair()
        for packet in packets { try await a.write(data: packet) }

        var reassembled = ""
        for _ in packets {
            let payload = try #require(try await PktLine.decodeFrom(stream: b))
            reassembled += String(decoding: payload, as: UTF8.self)
        }
        #expect(reassembled == long)
    }

    @Test("A signed length prefix is rejected", arguments: ["+100", "-001", " 100", "00g0"])
    func rejectsNonHexLength(prefix: String) throws {
        // `Int("+12f", radix: 16)` and `Int("-001", radix: 16)` both parse, so
        // the old `Int(lengthString, radix: 16)` accepted them: a negative
        // length fell through the "too short" guard and a signed positive one
        // desynchronised the stream.
        #expect(throws: BltGitError.self) {
            try PktLine.decodeLength(Data(prefix.utf8))
        }
    }

    @Test("Protocol v2 markers are rejected rather than read as payload")
    func rejectsUnsupportedMarkers() async throws {
        for marker in ["0001", "0002", "0003"] {
            let (a, b) = InMemoryStream.makePair()
            try await a.write(data: Data(marker.utf8))
            await #expect(throws: BltGitError.self) {
                try await PktLine.decodeFrom(stream: b)
            }
        }
    }

    @Test("A truncated length prefix is rejected")
    func rejectsTruncatedPrefix() throws {
        #expect(throws: BltGitError.self) { try PktLine.decodeLength(Data("00".utf8)) }
    }
}

// MARK: - Chunked transfer

@Suite("Chunked transfer")
struct ChunkedTransferTests {

    /// Runs one sender and one receiver against each other.
    private func transfer(_ payload: Data,
                          chunkSize: Int = 4096,
                          resumeStore: ResumeStore? = nil) async throws -> Data {
        let (senderStream, receiverStream) = InMemoryStream.makePair()
        let sender = ChunkedTransfer(stream: senderStream,
                                     chunkSize: chunkSize,
                                     resumeStore: resumeStore)
        let receiver = ChunkedTransfer(stream: receiverStream,
                                       chunkSize: chunkSize,
                                       resumeStore: resumeStore)
        async let sent: Void = sender.send(data: payload)
        let received = try await receiver.receive()
        try await sent
        return received
    }

    @Test("Payloads of many sizes arrive byte for byte",
          arguments: [0, 1, 100, 4095, 4096, 4097, 20_000, 100_000])
    func payloadsRoundTrip(size: Int) async throws {
        let payload = Data((0..<size).map { UInt8(($0 &* 31 &+ 7) % 251) })
        let received = try await transfer(payload)
        #expect(received == payload, "a \(size) byte payload should arrive unchanged")
    }

    @Test("A payload that is a slice of a larger buffer is sent correctly")
    func sendsFromSlice() async throws {
        // `data[offset ..< offset + length]` indexes from zero, but a `Data`
        // slice keeps its parent's indices — so handing `send` a slice used to
        // read past the end of the buffer, or trap.
        let backing = Data((0..<10_000).map { UInt8($0 % 251) })
        let slice = backing[2_000..<9_000]
        let received = try await transfer(Data(slice), chunkSize: 1024)
        #expect(received == Data(slice))
        #expect(received.count == 7_000)
    }

    @Test("A receiver refuses a chunk larger than the agreed chunk size")
    func rejectsOversizedChunk() async throws {
        let (senderStream, receiverStream) = InMemoryStream.makePair()
        let receiver = ChunkedTransfer(stream: receiverStream, chunkSize: 1024, resumeStore: nil)

        // A hand-written session header declaring a 4 GB chunk. Without the
        // bound the receiver would try to allocate it and wait for bytes that
        // are never coming.
        var header = Data()
        header.appendBigEndian(ChunkedTransfer.protocolVersion)
        header.appendBigEndian(UInt16(0))
        header.appendBigEndian(UInt64(1234))
        header.appendBigEndian(UInt32(1))        // totalChunks
        header.appendBigEndian(UInt32(1024))     // totalBytes
        try await senderStream.write(data: header)

        let receiving = Task { try await receiver.receive() }
        _ = try await senderStream.read(count: 4)     // the resume reply

        var frame = Data()
        frame.appendBigEndian(UInt32(0))
        frame.appendBigEndian(UInt32.max)             // absurd chunk length
        try await senderStream.write(data: frame)

        await #expect(throws: BltGitError.self) { try await receiving.value }
    }

    @Test("A receiver refuses a header whose chunk count disagrees with its size")
    func rejectsInconsistentHeader() async throws {
        let (senderStream, receiverStream) = InMemoryStream.makePair()
        let receiver = ChunkedTransfer(stream: receiverStream, chunkSize: 1024, resumeStore: nil)

        var header = Data()
        header.appendBigEndian(ChunkedTransfer.protocolVersion)
        header.appendBigEndian(UInt16(0))
        header.appendBigEndian(UInt64(1))
        header.appendBigEndian(UInt32(99))       // claims 99 chunks...
        header.appendBigEndian(UInt32(1024))     // ...for 1 chunk of data
        try await senderStream.write(data: header)

        await #expect(throws: BltGitError.self) { _ = try await receiver.receive() }
    }

    @Test("A peer on a different transfer protocol version is reported, not misparsed")
    func rejectsForeignProtocolVersion() async throws {
        let (senderStream, receiverStream) = InMemoryStream.makePair()
        let receiver = ChunkedTransfer(stream: receiverStream, resumeStore: nil)

        var header = Data()
        header.appendBigEndian(UInt16(99))       // not our version
        header.appendBigEndian(UInt16(0))
        header.appendBigEndian(UInt64(1))
        header.appendBigEndian(UInt32(1))
        header.appendBigEndian(UInt32(10))
        try await senderStream.write(data: header)

        await #expect(throws: BltGitError.incompatibleProtocol(
            peer: 99, ours: ChunkedTransfer.protocolVersion)) {
            _ = try await receiver.receive()
        }
    }

    @Test("A transfer cut off mid-stream resumes from its checkpoint")
    func resumesAfterConnectionDrop() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url.appendingPathComponent("resume"))

        let chunkSize = 1024
        let payload = Data((0..<60_000).map { UInt8(($0 &* 17 &+ 3) % 251) })

        // --- Attempt 1: the link drops part way through. ---
        let (sender1, receiver1) = InMemoryStream.makePair()
        // Fail well past the 8-chunk metadata checkpoint so there is real
        // progress to resume from.
        sender1.failAfterWriting(bytes: 20_000)

        let send1 = ChunkedTransfer(stream: sender1, chunkSize: chunkSize,
                                    resumeStore: store, onNote: nil)
        let receive1 = ChunkedTransfer(stream: receiver1, chunkSize: chunkSize,
                                       resumeStore: store, onNote: nil)
        async let attempt1: Data = receive1.receive()
        _ = try? await send1.send(data: payload)
        _ = try? await attempt1

        let checkpoint = try #require(store.loadMeta(sessionID: ResumeStore.computeSessionID(for: payload)),
                                      "the interrupted transfer should have left a checkpoint")
        #expect(checkpoint.receivedBytes > 0, "some bytes should have been committed")
        #expect(checkpoint.receivedBytes < payload.count, "the transfer should not have finished")
        #expect(Int(checkpoint.nextExpectedSeq) * chunkSize == checkpoint.receivedBytes,
                "the checkpoint must stay on a chunk boundary, or resume splices at the wrong offset")

        // --- Attempt 2: a fresh link, the same pack, the same store. ---
        let (sender2, receiver2) = InMemoryStream.makePair()
        let noted = NoteCollector()
        let send2 = ChunkedTransfer(stream: sender2, chunkSize: chunkSize,
                                    resumeStore: store, onNote: nil)
        let receive2 = ChunkedTransfer(stream: receiver2, chunkSize: chunkSize,
                                       resumeStore: store, onNote: { noted.add($0) })
        async let attempt2: Data = receive2.receive()
        try await send2.send(data: payload)
        let received = try await attempt2

        #expect(received == payload, "the resumed transfer must reassemble the original bytes exactly")
        #expect(noted.messages.contains { $0.contains("Resuming") },
                "the second attempt should have resumed rather than started over")
        #expect(store.loadMeta(sessionID: ResumeStore.computeSessionID(for: payload)) == nil,
                "a completed transfer should clear its checkpoint")
    }

    @Test("A checkpoint that does not match the incoming pack is discarded")
    func rejectsMismatchedCheckpoint() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url.appendingPathComponent("resume"))

        let payload = Data((0..<8_000).map { UInt8($0 % 251) })
        let sessionID = ResumeStore.computeSessionID(for: payload)

        // A checkpoint claiming bytes that are not on disk, as a crash or a
        // truncated file would leave. Resuming from it would hand git a pack
        // with a hole in it.
        store.saveMeta(ResumeMetadata(sessionID: sessionID,
                                      totalBytes: payload.count,
                                      chunkSize: 1024,
                                      receivedBytes: 4096,
                                      nextExpectedSeq: 4))

        let received = try await transfer(payload, chunkSize: 1024, resumeStore: store)
        #expect(received == payload, "the transfer should start over and still be correct")
    }

    @Test("A checkpoint from a different chunk size is discarded")
    func rejectsCheckpointFromDifferentChunkSize() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url.appendingPathComponent("resume"))

        let payload = Data((0..<8_000).map { UInt8($0 % 251) })
        let sessionID = ResumeStore.computeSessionID(for: payload)
        store.saveMeta(ResumeMetadata(sessionID: sessionID,
                                      totalBytes: payload.count,
                                      chunkSize: 512,          // not the size now in use
                                      receivedBytes: 2048,
                                      nextExpectedSeq: 4))

        let received = try await transfer(payload, chunkSize: 1024, resumeStore: store)
        #expect(received == payload)
    }
}

/// Collects the notes a transfer emits.
final class NoteCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var messages: [String] { lock.withLock { stored } }
    func add(_ message: String) { lock.withLock { stored.append(message) } }
}

// MARK: - Resume store

@Suite("Resume store")
struct ResumeStoreTests {

    @Test("Session IDs distinguish packs that differ only after their first bytes")
    func sessionIDsDependOnWholeContent() {
        // The first version hashed only the length and the first 512 bytes.
        // Packs start with a fixed signature, a version and an object count, so
        // two packs of the same size collided easily — and a collision made the
        // receiver resume someone else's partial file.
        var first = Data(repeating: 0xAB, count: 4096)
        var second = Data(repeating: 0xAB, count: 4096)
        first[4000] = 0x01
        second[4000] = 0x02

        #expect(first.count == second.count)
        #expect(first.prefix(512) == second.prefix(512),
                "the two packs are identical over the range the old hash covered")
        #expect(ResumeStore.computeSessionID(for: first)
                != ResumeStore.computeSessionID(for: second))
    }

    @Test("The same pack always gets the same session ID")
    func sessionIDIsStable() {
        let payload = Data((0..<5000).map { UInt8($0 % 251) })
        #expect(ResumeStore.computeSessionID(for: payload)
                == ResumeStore.computeSessionID(for: payload))
    }

    @Test("A partial file is truncated to the bytes the checkpoint accounts for")
    func truncatesUncommittedTail() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url)

        store.appendToPartial(sessionID: 7, chunk: Data(repeating: 1, count: 100))
        store.appendToPartial(sessionID: 7, chunk: Data(repeating: 2, count: 50))

        // Only 100 bytes were ever recorded in a checkpoint; the rest is a tail
        // written after the last save and must go.
        let loaded = try #require(store.loadAndTruncatePartial(sessionID: 7, safeBytes: 100))
        #expect(loaded.count == 100)
        #expect(loaded.allSatisfy { $0 == 1 })

        // A second load sees the truncated length, not the original.
        #expect(store.loadAndTruncatePartial(sessionID: 7, safeBytes: 100)?.count == 100)
    }

    @Test("A partial file shorter than its checkpoint is refused")
    func refusesShortPartial() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url)

        store.appendToPartial(sessionID: 9, chunk: Data(repeating: 1, count: 10))
        #expect(store.loadAndTruncatePartial(sessionID: 9, safeBytes: 100) == nil,
                "a checkpoint promising more bytes than exist is not safe to resume")
    }

    @Test("Clearing a session removes both its files")
    func clearRemovesState() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url)

        store.saveMeta(ResumeMetadata(sessionID: 3, totalBytes: 10, chunkSize: 5,
                                      receivedBytes: 5, nextExpectedSeq: 1))
        store.appendToPartial(sessionID: 3, chunk: Data(repeating: 0, count: 5))
        #expect(store.loadMeta(sessionID: 3) != nil)

        store.clearSession(sessionID: 3)
        #expect(store.loadMeta(sessionID: 3) == nil)
        #expect(store.loadAndTruncatePartial(sessionID: 3, safeBytes: 0) == Data())
    }

    @Test("Stale state is pruned and current state is kept")
    func prunesStaleState() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = ResumeStore(directory: temp.url)

        store.saveMeta(ResumeMetadata(sessionID: 1, totalBytes: 10, chunkSize: 5,
                                      receivedBytes: 0, nextExpectedSeq: 0))
        store.appendToPartial(sessionID: 1, chunk: Data(repeating: 0, count: 5))

        #expect(store.pruneStale(olderThan: 3600) == 0, "fresh state should be left alone")
        #expect(store.loadMeta(sessionID: 1) != nil)

        // Everything is older than "a moment ago".
        #expect(store.pruneStale(olderThan: 0, now: Date().addingTimeInterval(60)) == 2)
        #expect(store.loadMeta(sessionID: 1) == nil)
    }

    @Test("A checkpoint is only consistent on a chunk boundary")
    func consistencyRequiresChunkBoundary() {
        let aligned = ResumeMetadata(sessionID: 1, totalBytes: 10_000, chunkSize: 1_000,
                                     receivedBytes: 4_000, nextExpectedSeq: 4)
        #expect(aligned.isConsistent(withDeclaredTotal: 10_000, chunkSize: 1_000))

        let misaligned = ResumeMetadata(sessionID: 1, totalBytes: 10_000, chunkSize: 1_000,
                                        receivedBytes: 4_321, nextExpectedSeq: 4)
        #expect(!misaligned.isConsistent(withDeclaredTotal: 10_000, chunkSize: 1_000))

        let wrongTotal = ResumeMetadata(sessionID: 1, totalBytes: 9_999, chunkSize: 1_000,
                                        receivedBytes: 4_000, nextExpectedSeq: 4)
        #expect(!wrongTotal.isConsistent(withDeclaredTotal: 10_000, chunkSize: 1_000))
    }
}

// MARK: - In-memory transport

@Suite("In-memory transport")
struct InMemoryStreamTests {

    @Test("Bytes written on one end arrive on the other, in order")
    func deliversInOrder() async throws {
        let (a, b) = InMemoryStream.makePair()
        try await a.write(data: Data([1, 2, 3]))
        try await a.write(data: Data([4, 5]))
        #expect(try await b.read(count: 5) == Data([1, 2, 3, 4, 5]))
    }

    @Test("A reader waiting on bytes is woken when they arrive")
    func wakesWaitingReader() async throws {
        let (a, b) = InMemoryStream.makePair()
        async let received: Data = b.read(count: 4)
        try await Task.sleep(nanoseconds: 10_000_000)
        try await a.write(data: Data([9, 9, 9, 9]))
        #expect(try await received == Data([9, 9, 9, 9]))
    }

    @Test("Buffered bytes are delivered even after the writer hangs up")
    func deliversBufferedBytesAfterClose() async throws {
        let (a, b) = InMemoryStream.makePair()
        try await a.write(data: Data([7, 7]))
        a.close()
        #expect(try await b.read(count: 2) == Data([7, 7]))
        await #expect(throws: StreamError.closed) { _ = try await b.read(count: 1) }
    }

    @Test("Reading from a closed stream reports closure rather than hanging")
    func reportsClosure() async throws {
        let (a, b) = InMemoryStream.makePair()
        a.close()
        await #expect(throws: StreamError.closed) { _ = try await b.read(count: 1) }
        await #expect(throws: StreamError.closed) { try await a.write(data: Data([1])) }
    }

    @Test("A simulated link failure stops delivery at the configured byte")
    func failureStopsAtLimit() async throws {
        let (a, b) = InMemoryStream.makePair()
        a.failAfterWriting(bytes: 3)
        try await a.write(data: Data([1, 2]))
        await #expect(throws: StreamError.closed) {
            try await a.write(data: Data([3, 4, 5]))
        }
        // The byte that fitted under the limit is still delivered.
        #expect(try await b.read(count: 3) == Data([1, 2, 3]))
    }
}
