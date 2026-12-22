import Foundation
import Testing
@testable import BltGitKit

// MARK: - Temporary directories

/// A directory removed when the test is done with it.
struct TempDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bltgit-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }

    func path(_ component: String) -> String {
        url.appendingPathComponent(component).path
    }
}

// MARK: - Git fixtures

/// A real git repository on disk, for tests that need real packfiles.
///
/// bltgit's whole job is driving `git`, so the tests drive real repositories
/// rather than a stub: a fake would not catch a bad `index-pack` invocation,
/// a ref written to the wrong place, or a pack git refuses.
struct TestRepo {
    let manager: RepoManager
    var url: URL { manager.repoURL }
    var path: String { manager.repoURL.path }

    private static let git = GitRunner.shared

    @discardableResult
    init(at path: String, initialBranch: String = "main") throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true)
        try Self.git.runChecked(
            ["init", "--quiet", "--initial-branch=\(initialBranch)"],
            in: URL(fileURLWithPath: path))
        manager = try RepoManager(path: path)
        try configureIdentity()
    }

    /// Wraps an existing repository.
    init(existing manager: RepoManager) {
        self.manager = manager
    }

    private func configureIdentity() throws {
        // Set locally so the suite does not depend on, or disturb, the global
        // git config of whoever runs it.
        try Self.git.runChecked(["config", "user.email", "test@bltgit.invalid"], in: url)
        try Self.git.runChecked(["config", "user.name", "bltgit tests"], in: url)
        try Self.git.runChecked(["config", "commit.gpgsign", "false"], in: url)
    }

    /// Makes sure a repository created by `RepoManager.initialize` can commit.
    func ensureIdentity() throws {
        try configureIdentity()
    }

    @discardableResult
    func writeFile(_ name: String, contents: String) throws -> URL {
        let target = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: target, atomically: true, encoding: .utf8)
        return target
    }

    /// Writes a file and commits it, returning the new commit's object ID.
    @discardableResult
    func commit(_ message: String,
                file: String = "file.txt",
                contents: String? = nil) throws -> String {
        try writeFile(file, contents: contents ?? "\(message)\n")
        try Self.git.runChecked(["add", "--all"], in: url)
        try Self.git.runChecked(
            ["-c", "user.email=test@bltgit.invalid",
             "-c", "user.name=bltgit tests",
             "commit", "--quiet", "--no-gpg-sign", "-m", message],
            in: url)
        guard let head = manager.headCommit() else {
            Issue.record("commit \"\(message)\" produced no HEAD")
            return ""
        }
        return head
    }

    func createBranch(_ name: String) throws {
        try Self.git.runChecked(["checkout", "--quiet", "-b", name], in: url)
    }

    func checkout(_ name: String) throws {
        try Self.git.runChecked(["checkout", "--quiet", name], in: url)
    }

    func fileContents(_ name: String) -> String? {
        try? String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)
    }

    func refs() throws -> [String: String] {
        try manager.allRefs()
    }

    /// Commit subjects reachable from `ref`, newest first.
    func commitSubjects(_ ref: String = "HEAD") -> [String] {
        guard let result = try? Self.git.run(
            ["log", "--pretty=format:%s", ref], in: url), result.succeeded
        else { return [] }
        return result.lines
    }
}

// MARK: - Two-peer harness

/// Runs a real ``GitServer`` and a real ``GitClient`` against each other over an
/// ``InMemoryStream`` pair, with two real git repositories behind them.
///
/// This is the simulation that replaces needing two Macs: everything above the
/// Bluetooth radio — pkt-line framing, request parsing, negotiation, chunked
/// transfer, packfile generation and import, ref updates — is the same code
/// that runs on hardware. Only ``DataStream`` is swapped out.
enum PeerSession {

    /// Runs one session: `clientWork` talks to a server backed by `serverRepo`.
    ///
    /// - Returns: whatever `clientWork` returned.
    @discardableResult
    static func run<T: Sendable>(
        serverRepo: RepoManager,
        clientRepo: RepoManager,
        clientWork: @Sendable @escaping (GitClient) async throws -> T
    ) async throws -> T {
        let (clientStream, serverStream) = InMemoryStream.makePair()

        let server = GitServer(stream: serverStream,
                               repo: serverRepo,
                               resumeStore: nil,
                               showsProgress: false,
                               onNote: nil)
        let client = GitClient(stream: clientStream,
                               repo: clientRepo,
                               resumeStore: nil,
                               showsProgress: false,
                               onNote: nil)

        // The server runs concurrently, exactly as it does when a peer connects.
        async let served: Void = {
            do {
                try await server.serve()
            } catch {
                // The client decides whether the session succeeded; a server
                // error surfaces there as a closed stream or a bad reply.
                serverStream.close()
            }
        }()

        do {
            let result = try await clientWork(client)
            _ = await served
            clientStream.close()
            serverStream.close()
            return result
        } catch {
            clientStream.close()
            serverStream.close()
            _ = await served
            throw error
        }
    }

    /// Runs a session and reports what the server did, alongside the client's result.
    static func runReportingOperation<T: Sendable>(
        serverRepo: RepoManager,
        clientRepo: RepoManager,
        clientWork: @Sendable @escaping (GitClient) async throws -> T
    ) async throws -> (clientResult: T, serverError: Error?) {
        let (clientStream, serverStream) = InMemoryStream.makePair()

        let server = GitServer(stream: serverStream,
                               repo: serverRepo,
                               resumeStore: nil,
                               showsProgress: false,
                               onNote: nil)
        let client = GitClient(stream: clientStream,
                               repo: clientRepo,
                               resumeStore: nil,
                               showsProgress: false,
                               onNote: nil)

        let errorBox = ErrorBox()
        async let served: Void = {
            do { try await server.serve() }
            catch {
                errorBox.set(error)
                serverStream.close()
            }
        }()

        defer {
            clientStream.close()
            serverStream.close()
        }
        let result = try await clientWork(client)
        _ = await served
        return (result, errorBox.value)
    }
}

/// Carries an error out of a concurrently-running task.
final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    var value: Error? { lock.withLock { stored } }
    func set(_ error: Error) { lock.withLock { stored = error } }
}

// MARK: - Pairing console double

/// A ``PairingConsole`` driven by a script instead of a terminal.
final class ScriptedConsole: PairingConsole, @unchecked Sendable {
    private let lock = NSLock()
    private var pinToEnter: String?
    /// Consulted when a PIN is asked for, if no fixed one was given.
    ///
    /// The PIN only exists once the server has displayed it, which happens part
    /// way through the handshake — so a client console has to read it at the
    /// moment it is prompted, exactly as a person reads it off the other screen.
    private let pinProvider: (@Sendable () -> String?)?
    private var approve: Bool
    private var messages: [String] = []

    init(pinToEnter: String? = nil,
         approve: Bool = true,
         pinProvider: (@Sendable () -> String?)? = nil) {
        self.pinToEnter = pinToEnter
        self.approve = approve
        self.pinProvider = pinProvider
    }

    /// Everything shown to the operator.
    var transcript: [String] { lock.withLock { messages } }

    /// The PIN the server displayed, read out of the transcript.
    var displayedPIN: String? {
        for message in transcript {
            for word in message.split(whereSeparator: { !$0.isNumber }) where word.count == 6 {
                return String(word)
            }
        }
        return nil
    }

    /// Sets the PIN this console will type when asked.
    func setPIN(_ pin: String) { lock.withLock { pinToEnter = pin } }

    func display(_ message: String) { lock.withLock { messages.append(message) } }

    func readPIN(prompt: String) async -> String? {
        let fixed: String? = lock.withLock {
            messages.append(prompt)
            return pinToEnter
        }
        if let fixed { return fixed }
        return pinProvider?()
    }

    func confirm(prompt: String) async -> Bool {
        lock.withLock {
            messages.append(prompt)
            return approve
        }
    }
}
