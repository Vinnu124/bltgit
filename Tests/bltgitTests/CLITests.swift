import Foundation
import Testing
@testable import BltGitKit

@Suite("Command line parsing")
struct CommandParserTests {

    /// Parses, or records an issue and returns nil.
    private func parse(_ arguments: [String]) -> Command? {
        do { return try CommandParser.parse(arguments: ["bltgit"] + arguments) }
        catch { return nil }
    }

    // MARK: serve

    @Test("Bare serve defaults to the current directory")
    func serveDefaultsToCurrentDirectory() {
        let command = parse(["serve"]) as? ServeCommand
        #expect(command?.path == FileManager.default.currentDirectoryPath)
        #expect(command?.isLongRunning == true, "serve waits for connections rather than returning")
    }

    @Test("Serve accepts an explicit path")
    func serveAcceptsPath() {
        #expect((parse(["serve", "/tmp/some-repo"]) as? ServeCommand)?.path == "/tmp/some-repo")
    }

    @Test("Serve rejects extra positional arguments")
    func serveRejectsExtraArguments() {
        #expect(parse(["serve", "/tmp/a", "/tmp/b"]) == nil)
    }

    // MARK: discover

    @Test("Discover defaults to a ten second scan")
    func discoverDefaultTimeout() {
        #expect((parse(["discover"]) as? DiscoverCommand)?.timeout
                == CommandParser.defaultDiscoverTimeout)
    }

    @Test("Discover accepts an explicit timeout")
    func discoverAcceptsTimeout() {
        #expect((parse(["discover", "--timeout", "30"]) as? DiscoverCommand)?.timeout == 30)
    }

    @Test("Discover rejects a malformed timeout", arguments: ["abc", "0", "-5", "1.5", ""])
    func discoverRejectsBadTimeout(value: String) {
        // Reported rather than ignored, so a typo does not quietly fall back to
        // the default and look like it worked.
        #expect(parse(["discover", "--timeout", value]) == nil)
    }

    @Test("Discover rejects a timeout flag with no value")
    func discoverRejectsMissingTimeoutValue() {
        #expect(parse(["discover", "--timeout"]) == nil)
    }

    // MARK: log

    @Test("Log defaults to twenty commits and honours --count")
    func logCountParsing() {
        #expect((parse(["log", "MyMac"]) as? LogCommand)?.count == CommandParser.defaultLogCount)

        let counted = parse(["log", "MyMac", "--count", "5"]) as? LogCommand
        #expect(counted?.count == 5)
        #expect(counted?.deviceName == "MyMac")
    }

    @Test("Log requires a device rather than reading a flag as one")
    func logRequiresDevice() {
        #expect(parse(["log", "--count", "5"]) == nil)
        #expect(parse(["log", "MyMac", "--count", "nope"]) == nil)
        #expect(parse(["log"]) == nil)
    }

    @Test("Flags may come before or after the device name")
    func flagOrderDoesNotMatter() {
        // The first parser matched on exact argument counts and fixed positions,
        // so `--count` had to be the fourth and fifth arguments exactly.
        #expect((parse(["log", "MyMac", "--count", "7"]) as? LogCommand)?.count == 7)
        #expect((parse(["log", "--count", "7", "MyMac"]) as? LogCommand)?.deviceName == "MyMac")
        #expect((parse(["log", "--count", "7", "MyMac"]) as? LogCommand)?.count == 7)
    }

    // MARK: pull

    @Test("Pull takes a device and an optional --force")
    func pullParsing() {
        let plain = parse(["pull", "MyMac"]) as? PullCommand
        #expect(plain?.deviceName == "MyMac")
        #expect(plain?.force == false)

        let forced = parse(["pull", "MyMac", "--force"]) as? PullCommand
        #expect(forced?.force == true)
        #expect(forced?.deviceName == "MyMac")
    }

    // MARK: other verbs

    @Test("Device-taking commands require exactly one device",
          arguments: ["ping", "pull", "fetch", "push", "status", "diff", "unpair"])
    func deviceCommandsRequireOneDevice(verb: String) {
        #expect(parse([verb]) == nil, "\(verb) with no device should not parse")
        #expect(parse([verb, "a", "b"]) == nil, "\(verb) with two devices should not parse")
        #expect(parse([verb, "MyMac"]) != nil, "\(verb) with one device should parse")
    }

    @Test("Clone needs a device and a directory")
    func cloneParsing() {
        let command = parse(["clone", "MyMac", "./dir"]) as? CloneCommand
        #expect(command?.deviceName == "MyMac")
        #expect(command?.directory == "./dir")
        #expect(parse(["clone", "MyMac"]) == nil)
        #expect(parse(["clone"]) == nil)
    }

    @Test("ping parses as PingCommand")
    func pingCommandParsing() {
        #expect(parse(["ping", "MyMac"]) is PingCommand)
    }

    @Test("Help parses as a command, not an unknown-argument fallback",
          arguments: ["help", "--help", "-h"])
    func helpCommandParsing(argument: String) {
        #expect(parse([argument]) is HelpCommand)
    }

    @Test("Version flags parse", arguments: ["version", "--version", "-v"])
    func versionCommandParsing(argument: String) {
        #expect(parse([argument]) is VersionCommand)
    }

    @Test("devices takes no arguments")
    func devicesParsing() {
        #expect(parse(["devices"]) is DevicesCommand)
        #expect(parse(["devices", "extra"]) == nil)
    }

    @Test("An unknown or missing command is reported as such")
    func unknownCommand() {
        #expect(throws: CommandParser.ParseError.unknownCommand("frobnicate")) {
            try CommandParser.parse(arguments: ["bltgit", "frobnicate"])
        }
        #expect(throws: CommandParser.ParseError.noCommand) {
            try CommandParser.parse(arguments: ["bltgit"])
        }
    }

    @Test("An unexpected option is named in the error")
    func unexpectedOptionIsNamed() throws {
        do {
            _ = try CommandParser.parse(arguments: ["bltgit", "status", "MyMac", "--wat"])
            Issue.record("expected --wat to be rejected")
        } catch let error as CommandParser.ParseError {
            #expect(error.description.contains("--wat"),
                    "the message should say which option was wrong, got: \(error.description)")
        }
    }

    // MARK: flag helper

    @Test("positiveIntFlag tells absent, valid and malformed apart")
    func positiveIntFlagParsing() {
        #expect(CommandParser.positiveIntFlag("--count", in: ["log", "Mac"]) == .absent)
        #expect(CommandParser.positiveIntFlag("--count", in: ["log", "Mac", "--count", "7"]) == .value(7))
        #expect(CommandParser.positiveIntFlag("--count", in: ["log", "Mac", "--count"]) == .malformed)
        #expect(CommandParser.positiveIntFlag("--count", in: ["log", "Mac", "--count", "0"]) == .malformed)
        #expect(CommandParser.positiveIntFlag("--count", in: ["log", "Mac", "--count", "-1"]) == .malformed)
    }

    // MARK: help text

    @Test("Help lists every verb the parser accepts")
    func helpCoversEveryVerb() {
        let help = CommandParser.helpText
        for verb in ["serve", "discover", "ping", "clone", "fetch", "pull",
                     "push", "log", "status", "diff", "devices", "unpair",
                     "help", "version"] {
            #expect(help.contains("bltgit \(verb)"), "help should document \"\(verb)\"")
        }
    }
}

// MARK: - Exit codes

@Suite("Exit codes")
struct ExitCodeTests {

    @Test("Each kind of failure gets its own exit code")
    func distinctCodes() {
        // A script around bltgit could not previously tell "device not found"
        // from "pull succeeded": several commands reported failure by printing
        // a line and returning normally, which exited 0.
        #expect(ExitCode.of(BltGitError.bluetoothPoweredOff) == ExitCode.bluetoothUnavailable)
        #expect(ExitCode.of(BltGitError.deviceNotFound(name: "x")) == ExitCode.deviceNotFound)
        #expect(ExitCode.of(BltGitError.notPaired(name: "x")) == ExitCode.deviceNotFound)
        #expect(ExitCode.of(BltGitError.connectionTimedOut(name: "x")) == ExitCode.connectionFailed)
        #expect(ExitCode.of(BltGitError.pairingRejected) == ExitCode.pairingFailed)
        #expect(ExitCode.of(BltGitError.pairingAuthenticationFailed) == ExitCode.pairingFailed)
        #expect(ExitCode.of(BltGitError.protocolViolation("x")) == ExitCode.protocolError)
        #expect(ExitCode.of(BltGitError.notAGitRepository(path: "x")) == ExitCode.repositoryError)
        #expect(ExitCode.of(BltGitError.workingTreeDirty(path: "x")) == ExitCode.wouldLoseWork)
        #expect(ExitCode.of(BltGitError.nonFastForward(branch: "refs/heads/main")) == ExitCode.wouldLoseWork)
        #expect(ExitCode.of(StreamError.closed) == ExitCode.connectionFailed)
        #expect(ExitCode.of(CommandParser.ParseError.noCommand) == ExitCode.usage)
        #expect(ExitCode.of(NSError(domain: "other", code: 1)) == ExitCode.failure)
    }

    @Test("Refusing to lose work is distinguishable from a transport failure")
    func wouldLoseWorkIsItsOwnCode() {
        #expect(ExitCode.wouldLoseWork != ExitCode.connectionFailed)
        #expect(ExitCode.wouldLoseWork != ExitCode.failure)
        #expect(ExitCode.success == 0)
    }
}

// MARK: - Error messages

@Suite("Error messages")
struct ErrorMessageTests {

    @Test("Every error renders as a sentence, not a userInfo dump")
    func everyErrorHasAMessage() {
        let errors: [BltGitError] = [
            .bluetoothPoweredOff, .bluetoothUnauthorized, .bluetoothUnsupported,
            .bluetoothUnavailable(state: "resetting"),
            .deviceNotFound(name: "Mac"), .notPaired(name: "Mac"),
            .connectionTimedOut(name: "Mac"),
            .connectionFailed(reason: "r"), .channelUnavailable(reason: "r"),
            .pairingRejected, .pairingIncorrectPIN, .pairingAuthenticationFailed,
            .protocolViolation("d"), .incompatibleProtocol(peer: 1, ours: 2),
            .transferFailed("d"), .notAGitRepository(path: "/p"),
            .gitCommandFailed(command: "c", status: 1, message: "m"),
            .gitUnavailable(path: "/p"), .workingTreeDirty(path: "/p"),
            .nonFastForward(branch: "refs/heads/main"),
            .targetDirectoryNotEmpty(path: "/p"),
        ]
        for error in errors {
            #expect(!error.description.isEmpty)
            #expect(!error.description.contains("userInfo"))
            #expect(describe(error) == error.description)
        }
    }

    @Test("A refused pull says how to resolve it")
    func divergedErrorSuggestsAWayForward() {
        let message = BltGitError.nonFastForward(branch: "refs/heads/feature").description
        #expect(message.contains("bltgit fetch"))
        #expect(message.contains("git merge refs/remotes/bltgit/feature"))
    }

    @Test("A dirty-tree refusal names the repository")
    func dirtyTreeErrorNamesPath() {
        #expect(BltGitError.workingTreeDirty(path: "/tmp/repo").description.contains("/tmp/repo"))
    }
}

// MARK: - Device matching

@Suite("Device matching")
struct DeviceMatchingTests {

    @Test("Matching is case-insensitive and accepts a UUID")
    func matchesNameOrUUID() {
        let identifier = "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D"
        #expect(matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: "mymac"))
        #expect(matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: "MYMAC"))
        #expect(matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: identifier))
        #expect(matchesDeviceIdentity(name: "MyMac", identifier: identifier,
                                      query: identifier.lowercased()))
        #expect(!matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: "other"))
        #expect(!matchesDeviceIdentity(name: "MyMac", identifier: identifier, query: "MyMa"),
                "matching is exact, not a prefix")
    }

    @Test("The advertised name identifies this Mac rather than the product")
    func advertisedNameIsTheHost() {
        // Every serving Mac used to advertise the literal name "bltgit", so
        // `bltgit pull <name>` could not tell two of them apart.
        let name = BluetoothIDs.localName
        #expect(!name.isEmpty)
        #expect(name.count <= 22, "the name has to fit in an advertisement")
        #expect(!name.contains(".local"))
    }
}

// MARK: - Status formatting

@Suite("Status formatting")
struct StatusFormattingTests {

    @Test("Branch names are aligned into a column")
    func alignsColumns() {
        let formatted = GitClient.formatStatus([
            .init(branch: "main", label: "up to date"),
            .init(branch: "a-much-longer-branch", label: "2 commits ahead"),
        ])
        let lines = formatted.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        let labelColumns = lines.map { line -> Int in
            line.distance(from: line.startIndex,
                          to: line.range(of: "up to date")?.lowerBound
                              ?? line.range(of: "2 commits ahead")!.lowerBound)
        }
        #expect(labelColumns[0] == labelColumns[1], "labels should start at the same column")
    }

    @Test("No branches reads as a sentence, not as empty output")
    func emptyStatus() {
        #expect(GitClient.formatStatus([]) == "No branches found.")
    }
}
