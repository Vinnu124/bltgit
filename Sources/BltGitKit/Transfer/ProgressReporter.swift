import Foundation

/// Draws a live transfer progress bar.
///
/// Writes ANSI escapes only when stdout is a terminal. The first version always
/// emitted them — including the "hide cursor" sequence, which it set in `init`
/// and only restored in `finish()`, so any error path between the two left the
/// user's terminal with no cursor.
/// Updates arrive from whichever task is driving the transfer, so the counters
/// are guarded by a lock rather than assumed to be single-threaded.
public final class ProgressReporter: @unchecked Sendable {

    private let totalBytes: Int?
    private let isInteractive: Bool
    private let startTime = Date()
    private let lock = NSLock()

    // Guarded by `lock`.
    private var transferredBytes = 0
    private var lastRenderTime = Date.distantPast
    private var spinnerIndex = 0
    private var finished = false

    private let spinnerFrames = ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"]

    /// Refresh rate cap, about 15 frames per second.
    private let minimumRenderInterval: TimeInterval = 0.067

    /// - Parameters:
    ///   - totalBytes: the expected size, when known. `nil` renders a byte count
    ///     and rate without a percentage.
    ///   - isInteractive: whether to animate. Defaults to whether stdout is a
    ///     terminal, so piped and CI output stays plain.
    public init(totalBytes: Int? = nil, isInteractive: Bool? = nil) {
        self.totalBytes = totalBytes
        self.isInteractive = isInteractive ?? (isatty(STDOUT_FILENO) == 1)
        if self.isInteractive {
            write("\u{1B}[?25l")   // hide cursor
        }
    }

    deinit {
        // Restore the cursor even if `finish()` was never reached.
        if isInteractive && !finished {
            write("\n\u{1B}[?25h")
        }
    }

    /// Records `bytesDiff` more bytes transferred, redrawing if it is time to.
    public func update(bytesDiff: Int) {
        let shouldRender: Bool = lock.withLock {
            transferredBytes += bytesDiff
            guard isInteractive else { return false }
            spinnerIndex = (spinnerIndex + 1) % spinnerFrames.count
            let now = Date()
            guard now.timeIntervalSince(lastRenderTime) >= minimumRenderInterval
                    || transferredBytes == totalBytes
            else { return false }
            lastRenderTime = now
            return true
        }
        if shouldRender { render() }
    }

    /// Draws the final state and the summary line. Safe to call more than once.
    public func finish() {
        let snapshot: (interactive: Bool, bytes: Int)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            if let totalBytes, transferredBytes < totalBytes {
                transferredBytes = totalBytes
            }
            return (isInteractive, transferredBytes)
        }
        guard let snapshot else { return }

        if snapshot.interactive {
            render()
            write("\n\u{1B}[?25h")
        }

        let elapsed = Date().timeIntervalSince(startTime)
        write(String(format: "Transferred %@ in %.2fs (%@/s)\n",
                     Self.formatBytes(snapshot.bytes),
                     elapsed,
                     Self.formatBytes(elapsed > 0 ? Int(Double(snapshot.bytes) / elapsed) : 0)))
    }

    // MARK: - Private

    private func render() {
        let (transferredBytes, spinnerIndex) = lock.withLock {
            (self.transferredBytes, self.spinnerIndex)
        }
        let elapsed = Date().timeIntervalSince(startTime)
        let rate = elapsed > 0 ? Int(Double(transferredBytes) / elapsed) : 0
        let spinner = spinnerFrames[spinnerIndex]

        if let total = totalBytes, total > 0 {
            let fraction = min(1.0, Double(transferredBytes) / Double(total))
            let width = 20
            let filled = Int(fraction * Double(width))
            let bar = String(repeating: "█", count: filled)
                + String(repeating: "░", count: width - filled)
            write(String(format: "\r\u{1B}[K %@ [%@] %5.1f%%  %@/%@  %@/s ",
                         spinner, bar, fraction * 100,
                         Self.formatBytes(transferredBytes),
                         Self.formatBytes(total),
                         Self.formatBytes(rate)))
        } else {
            write(String(format: "\r\u{1B}[K %@ Transferring  %@  %@/s ",
                         spinner,
                         Self.formatBytes(transferredBytes),
                         Self.formatBytes(rate)))
        }
    }

    private func write(_ string: String) {
        FileHandle.standardOutput.write(Data(string.utf8))
    }

    /// Formats a byte count for humans: `1.4 MB` rather than `1468006 bytes`.
    static func formatBytes(_ count: Int) -> String {
        let units = ["B", "KB", "MB", "GB"]
        var value = Double(count)
        var unit = 0
        while value >= 1024 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0
            ? "\(count) \(units[unit])"
            : String(format: "%.1f %@", value, units[unit])
    }
}
