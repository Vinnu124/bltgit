import Foundation

/// The result of running one `git` command.
public struct GitResult: Sendable {
    public let status: Int32
    public let standardOutput: Data
    public let standardError: String

    public var succeeded: Bool { status == 0 }

    /// Trimmed stdout as text.
    public var output: String {
        String(decoding: standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Non-empty lines of stdout.
    public var lines: [String] {
        output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
}

/// Runs `git` subprocesses.
///
/// Exists so every call site gets the same three things, which the original
/// code got inconsistently or not at all:
///
/// 1. **Exit status checking.** `setHead` and `checkout` ignored it entirely;
///    `generatePack` checked it but read stderr afterwards.
/// 2. **Deadlock-free pipe draining.** Reading stdout to EOF and only then
///    reading stderr deadlocks if git fills the 64 KB stderr pipe buffer first:
///    git blocks writing stderr, so it never closes stdout, so the read of
///    stdout never returns. Both pipes are drained concurrently here.
/// 3. **A resolved git executable.** `/usr/bin/git` was hardcoded, which is a
///    stub shim on macOS that fails outright if the command line tools are not
///    installed, and ignores a git from Homebrew or a custom toolchain.
public struct GitRunner: Sendable {

    /// Path to the git executable.
    public let executable: URL

    /// Resolves git once per process, preferring `$PATH`.
    public static let shared = GitRunner()

    public init(executable: URL? = nil) {
        self.executable = executable ?? Self.locateGit()
    }

    private static func locateGit() -> URL {
        let fm = FileManager.default
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for entry in pathEntries where !entry.isEmpty {
            let candidate = URL(fileURLWithPath: entry).appendingPathComponent("git")
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }

    /// Runs `git <arguments>` in `directory`.
    ///
    /// - Parameter standardInput: optional handle wired to git's stdin. Pass a
    ///   file handle rather than writing to a pipe when the payload may be
    ///   large: a pipe would deadlock once its buffer fills.
    @discardableResult
    public func run(_ arguments: [String],
                    in directory: URL,
                    standardInput: FileHandle? = nil) throws -> GitResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory

        // Keep git's behaviour independent of the user's config and terminal.
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"   // never block asking for credentials
        environment["GIT_PAGER"] = "cat"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        process.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        if let standardInput {
            process.standardInput = standardInput
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        do {
            try process.run()
        } catch {
            throw BltGitError.gitUnavailable(path: executable.path)
        }

        // Drain both pipes concurrently. See the note on this type.
        final class Box: @unchecked Sendable { var data = Data() }
        let errorBox = Box()
        let errorDrained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            errorBox.data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            errorDrained.signal()
        }

        let outputData = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        errorDrained.wait()

        let message = String(decoding: errorBox.data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return GitResult(status: process.terminationStatus,
                         standardOutput: outputData,
                         standardError: message)
    }

    /// Runs `git <arguments>` and throws unless it exits zero.
    @discardableResult
    public func runChecked(_ arguments: [String],
                           in directory: URL,
                           standardInput: FileHandle? = nil) throws -> GitResult {
        let result = try run(arguments, in: directory, standardInput: standardInput)
        guard result.succeeded else {
            throw BltGitError.gitCommandFailed(
                command: arguments.joined(separator: " "),
                status: result.status,
                message: result.standardError)
        }
        return result
    }

    /// Runs `git <arguments>` and reports only whether it exited zero.
    ///
    /// For the several commands used as predicates — `merge-base --is-ancestor`,
    /// `cat-file -e`, `rev-parse --git-dir` — where a non-zero exit is the
    /// answer rather than a failure.
    public func succeeds(_ arguments: [String], in directory: URL) -> Bool {
        ((try? run(arguments, in: directory))?.succeeded) ?? false
    }
}
