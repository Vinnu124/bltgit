import Foundation

class CommandParser {
    /// Number of commits `bltgit log` shows when `--count` is omitted.
    static let defaultLogCount = 20

    /// Result of looking for a `--flag N` pair that takes a positive integer.
    enum IntFlag: Equatable {
        case absent
        case value(Int)
        /// Present but unusable — missing its value, non-numeric, or non-positive.
        case malformed
    }

    /// Parses a `--flag N` pair out of `arguments`.
    ///
    /// A malformed value is reported rather than ignored, so a typo like
    /// `--count fiv` fails loudly instead of silently falling back to a default.
    static func positiveIntFlag(_ name: String, in arguments: [String]) -> IntFlag {
        guard let index = arguments.firstIndex(of: name) else { return .absent }
        guard index + 1 < arguments.count,
              let value = Int(arguments[index + 1]),
              value > 0 else {
            return .malformed
        }
        return .value(value)
    }

    static func parse(arguments: [String]) -> Command? {
        guard arguments.count > 1 else { return nil }
        
        let commandStr = arguments[1]
        
        switch commandStr {
        case "serve":
            if arguments.count == 2 {
                return ServeCommand()
            }
            if arguments.count == 3 {
                return ServeCommand(path: arguments[2])
            }
        case "discover":
            // bltgit discover [--timeout SECONDS]
            switch positiveIntFlag("--timeout", in: arguments) {
            case .absent:
                if arguments.count == 2 {
                    return DiscoverCommand()
                }
            case .value(let seconds):
                if arguments.count == 4 {
                    return DiscoverCommand(timeout: TimeInterval(seconds))
                }
            case .malformed:
                return nil
            }
        case "ping":
            if arguments.count == 3 {
                return PingCommand(deviceName: arguments[2])
            }
        case "pull":
            if arguments.count == 3 {
                return PullCommand(deviceName: arguments[2])
            }
        case "fetch":
            if arguments.count == 3 {
                return FetchCommand(deviceName: arguments[2])
            }
        case "push":
             if arguments.count == 3 {
                 return PushCommand(deviceName: arguments[2])
             }
        case "clone":
             if arguments.count == 4 {
                 return CloneCommand(deviceName: arguments[2], directory: arguments[3])
             }
        case "log":
            // bltgit log <device> [--count N]
            // <device> is positional, so reject a flag in its place rather than
            // scanning for a device literally named "--count".
            guard arguments.count >= 3, !arguments[2].hasPrefix("-") else {
                return nil
            }
            switch positiveIntFlag("--count", in: arguments) {
            case .absent:
                if arguments.count == 3 {
                    return LogCommand(deviceName: arguments[2], count: defaultLogCount)
                }
            case .value(let count):
                if arguments.count == 5 {
                    return LogCommand(deviceName: arguments[2], count: count)
                }
            case .malformed:
                return nil
            }
        case "status":
            if arguments.count == 3 {
                return StatusCommand(deviceName: arguments[2])
            }
        case "diff":
            if arguments.count == 3 {
                return DiffCommand(deviceName: arguments[2])
            }
        case "devices":
             return DevicesCommand()
        case "unpair":
            if arguments.count == 3 {
                return UnpairCommand(deviceName: arguments[2])
            }
        case "help", "--help", "-h":
            return HelpCommand()
        case "version", "--version", "-v":
            return VersionCommand()
        default:
             return nil
        }
        
        return nil
    }
    
    static func printHelp() {
        print("""
bltgit - Git Over Bluetooth

Usage:
  bltgit serve                  Serve the current directory over Bluetooth
  bltgit serve <path>           Serve the repo at <path> over Bluetooth
  bltgit discover               Discover nearby bltgit devices
  bltgit discover --timeout N   Scan for N seconds instead of the default 10
  bltgit ping <device>          Test connection and pairing with <device>
  bltgit pull <device>          Pull commits from <device> (fetch + checkout)
  bltgit fetch <device>         Fetch commits into refs/remotes/bltgit/ without checkout
  bltgit push <device>          Push commits to <device>
  bltgit clone <device> <dir>   Clone repo from <device> into <dir>
  bltgit log <device>           Show recent commits on <device> without pulling
  bltgit log <device> --count N Show the last N commits (default: 20)
  bltgit diff <device>          Show what would be pulled from <device>
  bltgit status <device>        Compare local branches with <device> (no data transferred)
  bltgit devices                List trusted devices
  bltgit unpair <device>        Remove a trusted device (next connect will re-prompt PIN)
  bltgit help                   Show this help text
  bltgit version                Show the bltgit version

Device arguments accept either the device name (case-insensitive) or the
UUID printed by 'bltgit discover'.
""")
    }
}
