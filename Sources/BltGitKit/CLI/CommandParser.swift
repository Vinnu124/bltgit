import Foundation

/// Turns `argv` into a ``Command``.
public enum CommandParser {

    /// Commits `bltgit log` shows when `--count` is omitted.
    public static let defaultLogCount = 20

    /// Seconds `bltgit discover` scans for when `--timeout` is omitted.
    public static let defaultDiscoverTimeout: TimeInterval = 10

    /// Seconds a device-targeted command scans for before giving up.
    public static let defaultConnectTimeout: TimeInterval = 15

    /// Result of looking for a `--flag N` pair taking a positive integer.
    public enum IntFlag: Equatable {
        case absent
        case value(Int)
        /// Present but unusable: no value, not a number, or not positive.
        case malformed
    }

    /// Why parsing failed, so the CLI can say more than "unknown command".
    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case noCommand
        case unknownCommand(String)
        case badArguments(command: String, detail: String)

        public var description: String {
            switch self {
            case .noCommand:
                return "No command given."
            case .unknownCommand(let name):
                return "Unknown command \"\(name)\"."
            case .badArguments(let command, let detail):
                return "bltgit \(command): \(detail)"
            }
        }
    }

    /// Parses a `--flag N` pair out of `arguments`.
    ///
    /// A malformed value is reported rather than ignored, so a typo like
    /// `--count fiv` fails loudly instead of silently taking the default.
    public static func positiveIntFlag(_ name: String, in arguments: [String]) -> IntFlag {
        guard let index = arguments.firstIndex(of: name) else { return .absent }
        guard index + 1 < arguments.count,
              let value = Int(arguments[index + 1]),
              value > 0
        else { return .malformed }
        return .value(value)
    }

    /// Parses `arguments`, which include the program name at index 0.
    public static func parse(arguments: [String]) throws -> Command {
        guard arguments.count > 1 else { throw ParseError.noCommand }
        let name = arguments[1]
        var rest = Array(arguments.dropFirst(2))

        // Flags may appear anywhere after the verb; pull them out first so the
        // remainder is purely positional.
        let force = extractFlag("--force", from: &rest)
        let timeout = try extractPositiveInt("--timeout", from: &rest, command: name)
        let count = try extractPositiveInt("--count", from: &rest, command: name)

        func requireNoFlagsLeft() throws {
            if let stray = rest.first(where: { $0.hasPrefix("-") }) {
                throw ParseError.badArguments(
                    command: name, detail: "unexpected option \"\(stray)\"")
            }
        }
        func requirePositional(_ expected: Int, usage: String) throws {
            try requireNoFlagsLeft()
            guard rest.count == expected else {
                throw ParseError.badArguments(command: name, detail: "usage: bltgit \(usage)")
            }
        }

        let scanTimeout = timeout.map(TimeInterval.init) ?? defaultConnectTimeout

        switch name {
        case "serve":
            try requireNoFlagsLeft()
            guard rest.count <= 1 else {
                throw ParseError.badArguments(command: name, detail: "usage: bltgit serve [path]")
            }
            return ServeCommand(path: rest.first ?? FileManager.default.currentDirectoryPath)

        case "discover":
            try requirePositional(0, usage: "discover [--timeout SECONDS]")
            return DiscoverCommand(timeout: timeout.map(TimeInterval.init) ?? defaultDiscoverTimeout)

        case "ping":
            try requirePositional(1, usage: "ping <device>")
            return PingCommand(deviceName: rest[0], scanTimeout: scanTimeout)

        case "pull":
            try requirePositional(1, usage: "pull <device> [--force]")
            return PullCommand(deviceName: rest[0], force: force, scanTimeout: scanTimeout)

        case "fetch":
            try requirePositional(1, usage: "fetch <device>")
            return FetchCommand(deviceName: rest[0], scanTimeout: scanTimeout)

        case "push":
            try requirePositional(1, usage: "push <device>")
            return PushCommand(deviceName: rest[0], scanTimeout: scanTimeout)

        case "clone":
            try requirePositional(2, usage: "clone <device> <directory>")
            return CloneCommand(deviceName: rest[0], directory: rest[1], scanTimeout: scanTimeout)

        case "log":
            try requirePositional(1, usage: "log <device> [--count N]")
            return LogCommand(deviceName: rest[0],
                              count: count ?? defaultLogCount,
                              scanTimeout: scanTimeout)

        case "status":
            try requirePositional(1, usage: "status <device>")
            return StatusCommand(deviceName: rest[0], scanTimeout: scanTimeout)

        case "diff":
            try requirePositional(1, usage: "diff <device>")
            return DiffCommand(deviceName: rest[0], scanTimeout: scanTimeout)

        case "devices":
            try requirePositional(0, usage: "devices")
            return DevicesCommand()

        case "unpair":
            try requirePositional(1, usage: "unpair <device>")
            return UnpairCommand(deviceName: rest[0])

        case "help", "--help", "-h":
            return HelpCommand()

        case "version", "--version", "-v":
            return VersionCommand()

        default:
            throw ParseError.unknownCommand(name)
        }
    }

    // MARK: - Flag extraction

    private static func extractFlag(_ name: String, from arguments: inout [String]) -> Bool {
        guard let index = arguments.firstIndex(of: name) else { return false }
        arguments.remove(at: index)
        return true
    }

    private static func extractPositiveInt(_ name: String,
                                           from arguments: inout [String],
                                           command: String) throws -> Int? {
        switch positiveIntFlag(name, in: arguments) {
        case .absent:
            return nil
        case .malformed:
            throw ParseError.badArguments(
                command: command, detail: "\(name) needs a positive whole number")
        case .value(let value):
            guard let index = arguments.firstIndex(of: name) else { return value }
            arguments.removeSubrange(index...(index + 1))
            return value
        }
    }

    // MARK: - Help

    public static var helpText: String {
        """
        bltgit \(VersionInfo.version) — Git over Bluetooth, no network required

        Usage:
          bltgit serve [path]            Serve a repo over Bluetooth (default: current directory)
          bltgit discover                Discover nearby bltgit devices
          bltgit ping <device>           Check reachability and pairing with <device>
          bltgit clone <device> <dir>    Clone a repo from <device> into <dir>
          bltgit fetch <device>          Fetch into refs/remotes/bltgit/ without touching your tree
          bltgit pull <device>           Fetch, then fast-forward the current branch
          bltgit push <device>           Push the current branch to <device>
          bltgit log <device>            Show recent commits on <device> without pulling
          bltgit status <device>         Compare local branches with <device> (no data transferred)
          bltgit diff <device>           Show what would arrive from <device>
          bltgit devices                 List paired devices
          bltgit unpair <device>         Forget a paired device
          bltgit help                    Show this help
          bltgit version                 Show the version

        Options:
          --timeout SECONDS   How long to scan for devices (default: \(Int(defaultDiscoverTimeout)) for discover, \
        \(Int(defaultConnectTimeout)) otherwise)
          --count N           Commits for 'log' to show (default: \(defaultLogCount))
          --force             For 'pull': allow overwriting uncommitted changes

        Device arguments take either the device name (case-insensitive) or the
        UUID printed by 'bltgit discover'.

        Notes:
          pull is fast-forward only. If your branch and the peer's have diverged,
          bltgit leaves the fetched commits in refs/remotes/bltgit/<branch> for
          you to merge, rather than discarding either side's work.
        """
    }

    public static func printHelp() {
        print(helpText)
    }
}
