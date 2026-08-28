import Testing
import Foundation
@testable import bltgit

// MARK: - Helpers

struct TempDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func cleanup() throws {
        try FileManager.default.removeItem(at: url)
    }
}

// MARK: - Tests

@Suite("RepoManager Tests")
struct bltgitTests {

    @Test("Initializing a repo creates the folder and .git directory")
    func repoInitialization() throws {
        let temp = try TempDirectory()
        defer { try? temp.cleanup() }

        let repoPath = temp.url.appendingPathComponent("testRepo").path
        let repo = try RepoManager.initialize(at: repoPath)

        #expect(FileManager.default.fileExists(atPath: repoPath),
                "Repository folder should be created")

        let gitFolder = repo.repoURL.appendingPathComponent(".git").path
        #expect(FileManager.default.fileExists(atPath: gitFolder),
                ".git folder should be created and initialized")
    }

    @Test("A freshly initialized repo has no refs")
    func repoRefsEmptyInitially() throws {
        let temp = try TempDirectory()
        defer { try? temp.cleanup() }

        let repoPath = temp.url.appendingPathComponent("testRepoEmpty").path
        let repo = try RepoManager.initialize(at: repoPath)

        let refs = try repo.allRefs()
        #expect(refs.isEmpty, "A newly initialized repo should have no refs")
    }

    @Test("Command parser recognizes ping command")
    func pingCommandParsing() {
        let command = CommandParser.parse(arguments: ["bltgit", "ping", "MyMac"])
        #expect(command is PingCommand, "Expected 'ping' to parse as PingCommand")
    }

    @Test("Ping command requires a device argument")
    func pingCommandRequiresDevice() {
        let command = CommandParser.parse(arguments: ["bltgit", "ping"])
        #expect(command == nil, "Expected nil when ping is missing device argument")
    }

    // @MainActor: ServeCommand conforms to the @MainActor-isolated Command
    // protocol, so reading its stored properties is main-actor isolated too.
    @MainActor
    @Test("Bare serve defaults to the current directory")
    func serveDefaultsToCurrentDirectory() {
        let serve = CommandParser.parse(arguments: ["bltgit", "serve"]) as? ServeCommand
        #expect(serve?.path == FileManager.default.currentDirectoryPath)
    }

    @MainActor
    @Test("Serve accepts an explicit path")
    func serveAcceptsPath() {
        let serve = CommandParser.parse(arguments: ["bltgit", "serve", "/tmp/some-repo"]) as? ServeCommand
        #expect(serve?.path == "/tmp/some-repo")
    }

    @MainActor
    @Test("Discover defaults to a 10 second scan")
    func discoverDefaultTimeout() {
        let discover = CommandParser.parse(arguments: ["bltgit", "discover"]) as? DiscoverCommand
        #expect(discover?.timeout == 10.0)
    }

    @MainActor
    @Test("Discover accepts an explicit timeout")
    func discoverAcceptsTimeout() {
        let discover = CommandParser.parse(
            arguments: ["bltgit", "discover", "--timeout", "30"]
        ) as? DiscoverCommand
        #expect(discover?.timeout == 30.0)
    }

    @Test("Discover rejects a malformed timeout", arguments: ["abc", "0", "-5"])
    func discoverRejectsBadTimeout(value: String) {
        let command = CommandParser.parse(arguments: ["bltgit", "discover", "--timeout", value])
        #expect(command == nil, "Expected --timeout \(value) to be rejected")
    }

    @Test("Discover rejects a timeout flag with no value")
    func discoverRejectsMissingTimeoutValue() {
        #expect(CommandParser.parse(arguments: ["bltgit", "discover", "--timeout"]) == nil)
    }

    @MainActor
    @Test("Log defaults to 20 commits and honours --count")
    func logCountParsing() {
        let bare = CommandParser.parse(arguments: ["bltgit", "log", "MyMac"]) as? LogCommand
        #expect(bare?.count == CommandParser.defaultLogCount)

        let counted = CommandParser.parse(
            arguments: ["bltgit", "log", "MyMac", "--count", "5"]
        ) as? LogCommand
        #expect(counted?.count == 5)
        #expect(counted?.deviceName == "MyMac")
    }

    @Test("Log requires a device rather than treating a flag as one")
    func logRequiresDevice() {
        #expect(CommandParser.parse(arguments: ["bltgit", "log", "--count", "5"]) == nil)
        #expect(CommandParser.parse(arguments: ["bltgit", "log", "MyMac", "--count", "nope"]) == nil)
    }

    @Test("positiveIntFlag distinguishes absent, valid and malformed values")
    func positiveIntFlagParsing() {
        #expect(CommandParser.positiveIntFlag("--count", in: ["bltgit", "log", "Mac"]) == .absent)
        #expect(CommandParser.positiveIntFlag("--count", in: ["bltgit", "log", "Mac", "--count", "7"]) == .value(7))
        #expect(CommandParser.positiveIntFlag("--count", in: ["bltgit", "log", "Mac", "--count"]) == .malformed)
        #expect(CommandParser.positiveIntFlag("--count", in: ["bltgit", "log", "Mac", "--count", "0"]) == .malformed)
    }

    @Test("Serve rejects extra arguments")
    func serveRejectsExtraArguments() {
        #expect(CommandParser.parse(arguments: ["bltgit", "serve", "/tmp/a", "/tmp/b"]) == nil)
    }

    @Test("A freshly initialized repo is recognized as a git repository")
    func repoIsGitRepository() throws {
        let temp = try TempDirectory()
        defer { try? temp.cleanup() }

        let repoPath = temp.url.appendingPathComponent("servable").path
        let repo = try RepoManager.initialize(at: repoPath)
        #expect(repo.isGitRepository(), "An initialized repo should be detected as a git repository")

        let missing = try RepoManager(path: temp.url.appendingPathComponent("nope").path)
        #expect(!missing.isGitRepository(), "A nonexistent path should not be detected as a git repository")

        // git walks up to parent directories, so a plain directory only reads as
        // "not a repo" when the temp root it lives in isn't inside one either.
        if try !RepoManager(path: temp.url.path).isGitRepository() {
            let plainPath = temp.url.appendingPathComponent("plain").path
            try FileManager.default.createDirectory(atPath: plainPath, withIntermediateDirectories: true)
            let plain = try RepoManager(path: plainPath)
            #expect(!plain.isGitRepository(), "A plain directory should not be detected as a git repository")
        }
    }

    @Test("Help is a real command, not an unknown-argument fallback", arguments: ["help", "--help", "-h"])
    func helpCommandParsing(argument: String) {
        let command = CommandParser.parse(arguments: ["bltgit", argument])
        #expect(command is HelpCommand, "Expected '\(argument)' to parse as HelpCommand")
    }

    @Test("Version flags parse", arguments: ["version", "--version", "-v"])
    func versionCommandParsing(argument: String) {
        let command = CommandParser.parse(arguments: ["bltgit", argument])
        #expect(command is VersionCommand, "Expected '\(argument)' to parse as VersionCommand")
    }

    @Test("Unknown commands still parse as nil")
    func unknownCommandParsing() {
        #expect(CommandParser.parse(arguments: ["bltgit", "frobnicate"]) == nil)
        #expect(CommandParser.parse(arguments: ["bltgit"]) == nil)
    }

    @Test("Device matching is case-insensitive and supports UUIDs")
    func deviceMatchingIgnoresCase() {
        let identifier = "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D"

        #expect(matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: "mymac"))
        #expect(matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: identifier.lowercased()))
        #expect(!matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: "other"))
    }
}