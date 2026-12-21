import Foundation
import CryptoKit

// MARK: - Metadata model

/// Progress of a partially-completed receive, persisted so an interrupted
/// transfer can pick up where it left off.
public struct ResumeMetadata: Codable, Equatable, Sendable {
    /// Truncated SHA-256 of the pack being received. Identifies the transfer
    /// across process runs.
    public let sessionID: UInt64
    /// Total size the sender declared for this pack.
    public let totalBytes: Int
    /// Chunk size in force when these bytes were received.
    public let chunkSize: Int
    /// Bytes safely written to the partial file and accounted for in this record.
    public var receivedBytes: Int
    /// Next chunk sequence number expected (= number of whole chunks received).
    public var nextExpectedSeq: UInt32

    public init(sessionID: UInt64,
                totalBytes: Int,
                chunkSize: Int,
                receivedBytes: Int,
                nextExpectedSeq: UInt32) {
        self.sessionID = sessionID
        self.totalBytes = totalBytes
        self.chunkSize = chunkSize
        self.receivedBytes = receivedBytes
        self.nextExpectedSeq = nextExpectedSeq
    }

    /// Whether this record is self-consistent and safe to resume from.
    ///
    /// The sender resumes by seeking to `nextExpectedSeq * chunkSize`, so that
    /// product must equal the bytes we actually hold. If it does not — a
    /// truncated partial file, a build with a different chunk size, a record
    /// from a different pack that happened to land on the same ID — resuming
    /// would splice the pack together at the wrong offset and hand a corrupt
    /// packfile to `git index-pack`. Better to re-send from zero.
    public func isConsistent(withDeclaredTotal declaredTotal: Int, chunkSize currentChunkSize: Int) -> Bool {
        guard chunkSize == currentChunkSize,
              totalBytes == declaredTotal,
              receivedBytes >= 0,
              receivedBytes <= totalBytes,
              nextExpectedSeq <= UInt32(Int32.max)
        else { return false }
        return Int(nextExpectedSeq) * chunkSize == receivedBytes
    }
}

// MARK: - Store

/// Persists partial transfer state under `~/.config/bltgit/resume/`.
///
/// Files are named by session ID in hex:
///   - `<id>.json`    metadata
///   - `<id>.partial` the pack bytes received so far
public final class ResumeStore: @unchecked Sendable {

    public static let shared = ResumeStore(
        directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/bltgit/resume", isDirectory: true)
    )

    /// Partial transfers older than this are pruned on the next start-up, so an
    /// abandoned sync does not leave pack-sized files on disk indefinitely.
    public static let staleAfter: TimeInterval = 7 * 24 * 60 * 60

    private let directory: URL
    private let lock = NSLock()

    /// - Parameter directory: where state is kept. Tests pass a temp directory
    ///   so they never touch the real one in the user's home.
    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: - Paths

    private func url(for id: UInt64, ext: String) -> URL {
        directory.appendingPathComponent(String(format: "%016llx.%@", id, ext))
    }

    // MARK: - Metadata

    public func loadMeta(sessionID: UInt64) -> ResumeMetadata? {
        lock.withLock {
            guard let data = try? Data(contentsOf: url(for: sessionID, ext: "json")) else { return nil }
            return try? JSONDecoder().decode(ResumeMetadata.self, from: data)
        }
    }

    public func saveMeta(_ meta: ResumeMetadata) {
        lock.withLock {
            guard let data = try? JSONEncoder().encode(meta) else { return }
            // .atomic so the record is never observed half-written.
            try? data.write(to: url(for: meta.sessionID, ext: "json"), options: .atomic)
        }
    }

    // MARK: - Partial data

    /// Loads the partial pack, truncating it to exactly `safeBytes`.
    ///
    /// Bytes past `safeBytes` were written after the last metadata save, so they
    /// are not accounted for in any record and must be discarded.
    ///
    /// - Returns: the bytes held, or `nil` if the file is shorter than the
    ///   metadata claims — meaning the two disagree and resuming is unsafe.
    public func loadAndTruncatePartial(sessionID: UInt64, safeBytes: Int) -> Data? {
        lock.withLock {
            let path = url(for: sessionID, ext: "partial")
            guard safeBytes >= 0 else { return nil }
            guard FileManager.default.fileExists(atPath: path.path) else {
                return safeBytes == 0 ? Data() : nil
            }
            guard let handle = FileHandle(forUpdatingAtPath: path.path) else { return nil }
            defer { try? handle.close() }

            let raw = (try? handle.readToEnd()) ?? Data()
            guard raw.count >= safeBytes else {
                // The file lost bytes we had committed to. Start over rather
                // than resume from a hole.
                return nil
            }
            let safe = Data(raw.prefix(safeBytes))
            try? handle.truncate(atOffset: UInt64(safe.count))
            return safe
        }
    }

    /// Appends a received chunk to the partial file.
    public func appendToPartial(sessionID: UInt64, chunk: Data) {
        lock.withLock {
            let path = url(for: sessionID, ext: "partial")
            if !FileManager.default.fileExists(atPath: path.path) {
                FileManager.default.createFile(atPath: path.path, contents: nil)
            }
            guard let handle = FileHandle(forWritingAtPath: path.path) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: chunk)
        }
    }

    // MARK: - Cleanup

    /// Deletes all state for a session, on success or on abandonment.
    public func clearSession(sessionID: UInt64) {
        lock.withLock {
            try? FileManager.default.removeItem(at: url(for: sessionID, ext: "json"))
            try? FileManager.default.removeItem(at: url(for: sessionID, ext: "partial"))
        }
    }

    /// Removes resume state last modified more than ``staleAfter`` ago.
    @discardableResult
    public func pruneStale(olderThan age: TimeInterval = ResumeStore.staleAfter,
                           now: Date = Date()) -> Int {
        lock.withLock {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }

            var removed = 0
            for entry in entries where ["json", "partial"].contains(entry.pathExtension) {
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                guard let modified, now.timeIntervalSince(modified) > age else { continue }
                if (try? fm.removeItem(at: entry)) != nil { removed += 1 }
            }
            return removed
        }
    }

    // MARK: - Session ID

    /// Identifies a pack by the leading 8 bytes of its SHA-256.
    ///
    /// The previous implementation was FNV-1a over the pack's *length plus its
    /// first 512 bytes*. Packs begin with a fixed `PACK` signature, a version,
    /// and an object count, so two different packs of the same size with a
    /// similar object count collided readily — and a collision made the receiver
    /// resume a *different* pack's partial file, splicing two packs together and
    /// handing the result to `git index-pack`. Hashing the whole pack costs a
    /// few milliseconds and removes the failure mode.
    public static func computeSessionID(for data: Data) -> UInt64 {
        var digest = SHA256()
        withUnsafeBytes(of: UInt64(data.count).bigEndian) { digest.update(bufferPointer: $0) }
        digest.update(data: data)

        var result: UInt64 = 0
        for byte in digest.finalize().prefix(8) {
            result = result << 8 | UInt64(byte)
        }
        return result
    }
}
