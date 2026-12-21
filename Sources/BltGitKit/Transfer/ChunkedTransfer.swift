import Foundation

/// Reliable, resumable transfer of one packfile over a ``DataStream``.
///
/// ## Wire format
///
/// A session opens with a 20-byte header from the sender:
///
/// ```text
/// [2]  protocolVersion (UInt16 BE)
/// [2]  reserved, zero
/// [8]  sessionID       (UInt64 BE) — leading 8 bytes of SHA-256 over the pack
/// [4]  totalChunks     (UInt32 BE)
/// [4]  totalBytes      (UInt32 BE)
/// ```
///
/// The receiver replies with where it wants the sender to start:
///
/// ```text
/// [4]  resumeFromSeq   (UInt32 BE) — 0 for a fresh transfer
/// ```
///
/// Chunk frames then follow from `resumeFromSeq`:
///
/// ```text
/// [4]  sequenceNumber  (UInt32 BE)
/// [4]  length          (UInt32 BE) — 0 marks end of transfer
/// [n]  payload
/// ```
///
/// and each is acknowledged:
///
/// ```text
/// [4]  sequenceNumber  (UInt32 BE)
/// [1]  status          — 1 accepted, 0 rejected
/// ```
/// Driven by exactly one task at a time, which is also what ``DataStream``
/// requires of its reader and writer. All configuration is fixed at init, so
/// there is no mutable state for two tasks to disagree about; `@unchecked` is
/// needed only because the stored closures cannot be proven `Sendable` here.
public final class ChunkedTransfer: @unchecked Sendable {

    /// Bumped whenever the framing above changes incompatibly.
    public static let protocolVersion: UInt16 = 2

    /// Bytes per chunk. Both sides must agree: the sender resumes by seeking to
    /// `resumeFromSeq * chunkSize`.
    public static let defaultChunkSize = 60 * 1024

    /// Refuse a pack larger than this. Bounds how much a peer can make us
    /// allocate from a single declared size.
    public static let maxTransferBytes = 2 * 1024 * 1024 * 1024  // 2 GB

    private let stream: DataStream
    private let chunkSize: Int
    private let resumeStore: ResumeStore?

    /// Metadata is flushed every this many chunks. Larger means less disk
    /// traffic but more to re-send after a drop.
    private let metadataSaveInterval = 8

    // MARK: Callbacks

    /// Receives the number of bytes just confirmed sent or received.
    private let onProgress: (@Sendable (Int) -> Void)?

    /// Called once the session header has been exchanged, with
    /// `(sessionID, totalBytes, resumingFromSeq)`.
    private let onSessionStart: (@Sendable (UInt64, Int, UInt32) -> Void)?

    /// Receives human-readable notes about the transfer, such as resumption.
    private let onNote: (@Sendable (String) -> Void)?

    /// - Parameter resumeStore: where partial receives are checkpointed. `nil`
    ///   disables resume, which is what in-memory and test transfers want.
    public init(stream: DataStream,
                chunkSize: Int = ChunkedTransfer.defaultChunkSize,
                resumeStore: ResumeStore? = ResumeStore.shared,
                onProgress: (@Sendable (Int) -> Void)? = nil,
                onSessionStart: (@Sendable (UInt64, Int, UInt32) -> Void)? = nil,
                onNote: (@Sendable (String) -> Void)? = nil) {
        precondition(chunkSize > 0, "chunkSize must be positive")
        self.stream = stream
        self.chunkSize = chunkSize
        self.resumeStore = resumeStore
        self.onProgress = onProgress
        self.onSessionStart = onSessionStart
        self.onNote = onNote
    }

    // MARK: - Send

    public func send(data: Data) async throws {
        guard data.count <= Self.maxTransferBytes else {
            throw BltGitError.transferFailed(
                "pack of \(data.count) bytes exceeds the \(Self.maxTransferBytes) byte limit")
        }

        let sessionID = ResumeStore.computeSessionID(for: data)
        let totalChunks = UInt32((data.count + chunkSize - 1) / chunkSize)

        var header = Data(capacity: 20)
        header.appendBigEndian(Self.protocolVersion)
        header.appendBigEndian(UInt16(0))
        header.appendBigEndian(sessionID)
        header.appendBigEndian(totalChunks)
        header.appendBigEndian(UInt32(data.count))
        try await stream.write(data: header)

        let reply = try await stream.read(count: 4)
        let resumeFrom = reply.loadBigEndian(UInt32.self, at: 0)

        guard resumeFrom <= totalChunks else {
            throw BltGitError.protocolViolation(
                "peer asked to resume at chunk \(resumeFrom) of a \(totalChunks) chunk transfer")
        }

        onSessionStart?(sessionID, data.count, resumeFrom)

        var offset = Int(resumeFrom) * chunkSize
        if resumeFrom > 0 {
            onNote?("Resuming from chunk \(resumeFrom)/\(totalChunks) (\(offset) bytes already delivered)...")
            onProgress?(offset)
        }

        // Index arithmetic goes through `data.startIndex`. `Data` slices keep
        // the parent's indices, so the old `data[offset ..< offset + length]`
        // read past the end — or trapped — whenever `send` was handed a slice
        // rather than a freshly allocated `Data`.
        var seq = resumeFrom
        while offset < data.count {
            let length = min(chunkSize, data.count - offset)
            let start = data.index(data.startIndex, offsetBy: offset)
            let end = data.index(start, offsetBy: length)
            try await sendWithRetry(sequenceNumber: seq, chunkData: Data(data[start..<end]))
            offset += length
            seq += 1
            onProgress?(length)
        }

        // End-of-transfer sentinel.
        try await sendWithRetry(sequenceNumber: seq, chunkData: Data())
    }

    // MARK: - Receive

    public func receive() async throws -> Data {
        let header = try await stream.read(count: 20)
        let peerVersion = header.loadBigEndian(UInt16.self, at: 0)
        guard peerVersion == Self.protocolVersion else {
            throw BltGitError.incompatibleProtocol(peer: peerVersion, ours: Self.protocolVersion)
        }
        // Offsets follow the header layout documented on this type: version at
        // 0, two reserved bytes at 2, then the session ID at 4.
        let sessionID = header.loadBigEndian(UInt64.self, at: 4)
        let totalChunks = header.loadBigEndian(UInt32.self, at: 12)
        let declaredTotal = Int(header.loadBigEndian(UInt32.self, at: 16))

        guard declaredTotal <= Self.maxTransferBytes else {
            throw BltGitError.transferFailed(
                "peer declared a \(declaredTotal) byte pack, over the \(Self.maxTransferBytes) byte limit")
        }
        // A sender with N bytes sends ceil(N / chunkSize) chunks. Anything else
        // means the peer is using a different chunk size, and resuming against
        // it would splice the pack at the wrong offset.
        let expectedChunks = UInt32((declaredTotal + chunkSize - 1) / chunkSize)
        guard totalChunks == expectedChunks else {
            throw BltGitError.protocolViolation(
                "peer declared \(totalChunks) chunks for \(declaredTotal) bytes; expected \(expectedChunks)")
        }

        var accumulated = Data()
        var meta = ResumeMetadata(sessionID: sessionID,
                                  totalBytes: declaredTotal,
                                  chunkSize: chunkSize,
                                  receivedBytes: 0,
                                  nextExpectedSeq: 0)

        // Resume only from a record that is self-consistent and describes a pack
        // of the same size; otherwise discard it and start over.
        if let store = resumeStore,
           let saved = store.loadMeta(sessionID: sessionID),
           saved.isConsistent(withDeclaredTotal: declaredTotal, chunkSize: chunkSize),
           let partial = store.loadAndTruncatePartial(sessionID: sessionID, safeBytes: saved.receivedBytes),
           partial.count == saved.receivedBytes {
            accumulated = partial
            meta = saved
            onNote?("Resuming interrupted transfer from chunk \(meta.nextExpectedSeq)/\(totalChunks)...")
        } else if let store = resumeStore {
            store.clearSession(sessionID: sessionID)
        }

        var expectedSeq = meta.nextExpectedSeq

        var resumeReply = Data(capacity: 4)
        resumeReply.appendBigEndian(expectedSeq)
        try await stream.write(data: resumeReply)

        onSessionStart?(sessionID, declaredTotal, expectedSeq)
        if !accumulated.isEmpty { onProgress?(accumulated.count) }

        var sinceLastSave = 0

        while true {
            let frame = try await stream.read(count: 8)
            let seq = frame.loadBigEndian(UInt32.self, at: 0)
            let length = Int(frame.loadBigEndian(UInt32.self, at: 4))

            if length == 0 {
                try await sendAck(sequenceNumber: seq, status: 1)
                break
            }

            // Without this bound a peer can declare a 4 GB chunk and have us
            // try to allocate it while waiting for bytes that never come.
            guard length <= chunkSize else {
                throw BltGitError.protocolViolation(
                    "peer sent a \(length) byte chunk, over the \(chunkSize) byte chunk size")
            }
            guard accumulated.count + length <= declaredTotal else {
                throw BltGitError.protocolViolation(
                    "peer sent more bytes than the \(declaredTotal) it declared")
            }

            let chunk = try await stream.read(count: length)

            if seq == expectedSeq {
                accumulated.append(chunk)

                // Write the bytes before recording them. Crashing in between
                // leaves an uncommitted tail, which the next resume truncates;
                // the other order would claim bytes that are not on disk.
                resumeStore?.appendToPartial(sessionID: sessionID, chunk: chunk)
                try await sendAck(sequenceNumber: seq, status: 1)
                onProgress?(length)

                expectedSeq += 1
                meta.receivedBytes = accumulated.count
                meta.nextExpectedSeq = expectedSeq

                sinceLastSave += 1
                if sinceLastSave >= metadataSaveInterval {
                    resumeStore?.saveMeta(meta)
                    sinceLastSave = 0
                }
            } else if seq < expectedSeq {
                // A duplicate: our ACK was lost and the sender retried. Re-ACK.
                try await sendAck(sequenceNumber: seq, status: 1)
            } else {
                // Ahead of what we expect, so a chunk went missing. Reject it;
                // the sender re-sends from its own position.
                try await sendAck(sequenceNumber: seq, status: 0)
            }
        }

        guard accumulated.count == declaredTotal else {
            throw BltGitError.transferFailed(
                "received \(accumulated.count) bytes but the peer declared \(declaredTotal)")
        }

        resumeStore?.clearSession(sessionID: sessionID)
        return accumulated
    }

    // MARK: - Private

    private func sendWithRetry(sequenceNumber: UInt32, chunkData: Data) async throws {
        let maxAttempts = 3
        var lastError: Error?

        for attempt in 1...maxAttempts {
            do {
                var frame = Data(capacity: 8 + chunkData.count)
                frame.appendBigEndian(sequenceNumber)
                frame.appendBigEndian(UInt32(chunkData.count))
                frame.append(chunkData)
                try await stream.write(data: frame)

                let ack = try await stream.read(count: 5)
                let ackSeq = ack.loadBigEndian(UInt32.self, at: 0)
                if ackSeq == sequenceNumber && ack[ack.startIndex + 4] == 1 {
                    return
                }
                lastError = BltGitError.transferFailed(
                    "peer rejected chunk \(sequenceNumber) (acked \(ackSeq))")
            } catch let error as StreamError where error == .closed {
                // The link is gone; retrying on it cannot succeed. Resume state
                // is already on disk, so re-running the command picks up here.
                throw error
            } catch {
                lastError = error
                if attempt < maxAttempts {
                    onNote?("\nChunk \(sequenceNumber): \(error). Retry \(attempt)/\(maxAttempts - 1)...")
                }
            }
        }

        throw BltGitError.transferFailed(
            "chunk \(sequenceNumber) failed after \(maxAttempts) attempts" +
            (lastError.map { " (\($0))" } ?? ""))
    }

    private func sendAck(sequenceNumber: UInt32, status: UInt8) async throws {
        var ack = Data(capacity: 5)
        ack.appendBigEndian(sequenceNumber)
        ack.append(status)
        try await stream.write(data: ack)
    }
}

// MARK: - Big-endian helpers

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Reads a big-endian integer at `offset` bytes from the start of the slice.
    func loadBigEndian<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        let start = index(startIndex, offsetBy: offset)
        precondition(distance(from: start, to: endIndex) >= MemoryLayout<T>.size,
                     "loadBigEndian read past the end of the buffer")
        let end = index(start, offsetBy: MemoryLayout<T>.size)
        // Copy into a contiguous buffer: `Data` may be discontiguous, and
        // `withUnsafeBytes` on a slice of such a value does not necessarily see
        // the bytes at the offsets you expect.
        var value: T = 0
        for byte in self[start..<end] {
            value = value << 8 | T(truncatingIfNeeded: byte)
        }
        return value
    }
}
