import Foundation
import CoreBluetooth

/// One bltgit subcommand.
///
/// Only `run()` is main-actor isolated, not the whole type: CoreBluetooth needs
/// its work on the main RunLoop, but a parsed command is plain data that the
/// parser — and tests — should be able to build and inspect from anywhere.
public protocol Command: Sendable {
    /// Whether the command runs until interrupted rather than returning.
    /// `main` keeps the RunLoop alive for these instead of exiting.
    var isLongRunning: Bool { get }

    @MainActor
    func run() async throws
}

public extension Command {
    var isLongRunning: Bool { false }
}

// MARK: - Shared session setup

/// Scan, connect and pair, then hand a ready ``GitClient`` to the caller.
///
/// Seven commands used to repeat this sequence verbatim — around twenty lines
/// each of scan, resolve, connect, pair, `if paired { ... } else { print("Pairing failed.") }`.
/// Each copy also reported a missing device by printing a message and returning
/// normally, so `bltgit pull nonexistent` exited 0 and any script around it
/// could not tell success from failure.
@MainActor
enum RemoteSession {

    static func withClient<T>(
        deviceName: String,
        scanTimeout: TimeInterval,
        repositoryPath: String = FileManager.default.currentDirectoryPath,
        requireGitRepository: Bool = true,
        repository: RepoManager? = nil,
        quiet: Bool = false,
        body: @MainActor (GitClient, DiscoveredDevice) async throws -> T
    ) async throws -> T {
        let repo: RepoManager
        if let repository {
            repo = repository
        } else {
            repo = try RepoManager(path: repositoryPath)
            if requireGitRepository && !repo.isGitRepository() {
                throw BltGitError.notAGitRepository(path: repo.repoURL.path)
            }
        }

        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan(timeout: scanTimeout, stopAfterFinding: deviceName)
        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            throw BltGitError.deviceNotFound(name: deviceName)
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            stream: bridge,
            deviceName: device.name,
            identifier: device.identifier,
            isServer: false)
        guard paired else { throw BltGitError.pairingRejected }

        // Spelled out rather than as a ternary: a `@Sendable` closure type is
        // not inferred through `cond ? nil : { ... }`.
        let printNote: @Sendable (String) -> Void = { print($0) }
        let note: (@Sendable (String) -> Void)? = quiet ? nil : printNote
        let client = GitClient(stream: bridge,
                               repo: repo,
                               showsProgress: !quiet,
                               onNote: note)
        return try await body(client, device)
    }
}

// MARK: - serve

public struct ServeCommand: Command {
    public var path: String
    public var isLongRunning: Bool { true }

    public init(path: String = FileManager.default.currentDirectoryPath) {
        self.path = path
    }

    public func run() async throws {
        let repo = try RepoManager(path: path)
        guard repo.isGitRepository() else {
            // The error itself names the path; this only adds the way out.
            print("Run 'bltgit serve <path>' against a repo, or 'git init' there first.")
            throw BltGitError.notAGitRepository(path: repo.repoURL.path)
        }

        // Clear out resume state from transfers abandoned long ago.
        ResumeStore.shared.pruneStale()

        print("Serving \(repo.repoURL.path) as \"\(BluetoothIDs.localName)\"")
        print("Waiting for connections. Press Ctrl-C to stop.")

        // One session at a time. Two peers connecting at once would otherwise
        // run `git index-pack` and `git update-ref` against the same repository
        // concurrently, and the second ref update would race the first.
        let gate = SessionGate()

        let advertiser = Advertiser()
        advertiser.onError = { error in
            print("Bluetooth error: \(error)")
        }
        advertiser.onChannelOpened = { channel in
            let peer = channel.peer.identifier
            Task { @MainActor in
                guard await gate.begin() else {
                    print("Declining \(peer): another sync is already in progress.")
                    L2CAPServer.bridge(for: channel).close()
                    return
                }
                defer { Task { await gate.end() } }

                print("\nConnection from \(peer)")
                let bridge = L2CAPServer.bridge(for: channel)
                defer { bridge.close() }

                do {
                    let paired = try await PairingManager.shared.performPairing(
                        stream: bridge,
                        deviceName: TrustStore.shared.device(identifier: peer)?.name ?? "a new device",
                        identifier: peer,
                        isServer: true)
                    guard paired else {
                        print("Pairing refused.")
                        return
                    }
                    let operation = try await GitServer(stream: bridge, repo: repo).serve()
                    print("Served \(operation.rawValue) for \(peer).")
                } catch {
                    print("Session with \(peer) ended: \(describe(error))")
                }
                print("Waiting for connections. Press Ctrl-C to stop.")
            }
        }
        advertiser.startAdvertising()

        // Park forever; Ctrl-C ends the process.
        while true {
            try await Task.sleep(nanoseconds: 60 * 1_000_000_000)
        }
    }
}

/// Serialises incoming sessions so only one touches the repository at a time.
actor SessionGate {
    private var busy = false

    func begin() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    func end() { busy = false }
}

// MARK: - discover

public struct DiscoverCommand: Command {
    public var timeout: TimeInterval

    public init(timeout: TimeInterval = CommandParser.defaultDiscoverTimeout) {
        self.timeout = timeout
    }

    public func run() async throws {
        print("Scanning for nearby bltgit devices (\(Int(timeout))s)...")
        let devices = try await Scanner().scan(timeout: timeout)
        guard !devices.isEmpty else {
            print("No bltgit devices found nearby.")
            print("Make sure 'bltgit serve' is running on the other Mac and Bluetooth is on.")
            return
        }
        for device in devices {
            print("  \(device.name)  \(device.identifier)  RSSI \(device.rssi) dBm")
        }
    }
}

// MARK: - ping

public struct PingCommand: Command {
    public let deviceName: String
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String, scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        try await RemoteSession.withClient(
            deviceName: deviceName,
            scanTimeout: scanTimeout,
            requireGitRepository: false
        ) { _, device in
            print("Ping succeeded: paired and connected to \(device.name) (\(device.identifier)).")
        }
    }
}

// MARK: - fetch

public struct FetchCommand: Command {
    public let deviceName: String
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String, scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        try await RemoteSession.withClient(
            deviceName: deviceName, scanTimeout: scanTimeout
        ) { client, _ in
            let result = try await client.fetch()
            if result.updatedTrackingRefs.isEmpty {
                print("Already up to date.")
                return
            }
            print("Fetch complete.")
            for ref in result.updatedTrackingRefs.keys.sorted() {
                print("  \(ref)")
            }
            let branch = result.updatedTrackingRefs.keys
                .first { $0.hasPrefix(GitClient.trackingPrefix) }
                .map { String($0.dropFirst(GitClient.trackingPrefix.count)) } ?? "main"
            print("")
            print("To inspect:  git log refs/remotes/bltgit/\(branch)")
            print("To merge:    git merge refs/remotes/bltgit/\(branch)")
        }
    }
}

// MARK: - pull

public struct PullCommand: Command {
    public let deviceName: String
    public var force: Bool = false
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String,
                force: Bool = false,
                scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.force = force
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        try await RemoteSession.withClient(
            deviceName: deviceName, scanTimeout: scanTimeout
        ) { client, _ in
            let (_, outcome) = try await client.pull(allowCheckoutOverDirtyTree: force)
            switch outcome {
            case .upToDate:
                print("Already up to date.")
            case .cloned(let branch, let hash):
                print("Checked out \(branch) at \(hash.prefix(8)).")
            case .fastForwarded(let branch, let hash, let commits):
                print("Fast-forwarded \(branch) by \(commits) commit\(commits == 1 ? "" : "s") to \(hash.prefix(8)).")
            case .diverged(let branch, let ahead, let behind):
                print("""
                    \(branch) has diverged: \(ahead) local commit\(ahead == 1 ? "" : "s") the peer \
                    does not have, \(behind) of theirs you do not.
                    The peer's commits are in refs/remotes/bltgit/\(branch); nothing was changed locally.
                      git merge refs/remotes/bltgit/\(branch)
                      git rebase refs/remotes/bltgit/\(branch)
                    """)
            }
        }
    }
}

// MARK: - push

public struct PushCommand: Command {
    public let deviceName: String
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String, scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        try await RemoteSession.withClient(
            deviceName: deviceName, scanTimeout: scanTimeout
        ) { client, _ in
            let result = try await client.push()
            if result.alreadyUpToDate {
                print("Everything up to date.")
                return
            }
            for ref in result.accepted {
                print("  \(ref) updated")
            }
            for rejection in result.rejected {
                print("  \(rejection.ref) rejected: \(rejection.reason)")
            }
            if result.rejected.isEmpty {
                print("Push complete.")
            } else {
                throw BltGitError.transferFailed("the peer rejected \(result.rejected.count) ref update(s)")
            }
        }
    }
}

// MARK: - clone

public struct CloneCommand: Command {
    public let deviceName: String
    public let directory: String
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String,
                directory: String,
                scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.directory = directory
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        // Validate the destination before going near the radio, but create the
        // repository only once the peer answers — the first version ran
        // `git init` before scanning, so a failed scan left an empty repository
        // behind in the user's chosen directory.
        let target = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []
        if !contents.filter({ $0 != ".DS_Store" }).isEmpty {
            throw BltGitError.targetDirectoryNotEmpty(path: target.path)
        }

        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan(timeout: scanTimeout, stopAfterFinding: deviceName)
        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            throw BltGitError.deviceNotFound(name: deviceName)
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            stream: bridge,
            deviceName: device.name,
            identifier: device.identifier,
            isServer: false)
        guard paired else { throw BltGitError.pairingRejected }

        let repo = try RepoManager.initialize(at: target.path)
        let (_, outcome) = try await GitClient(stream: bridge, repo: repo).pull()

        switch outcome {
        case .cloned(let branch, let hash):
            print("Cloned into \(target.path) on \(branch) at \(hash.prefix(8)).")
        case .upToDate:
            print("Cloned into \(target.path), but the peer's repository has no commits.")
        case .fastForwarded(let branch, let hash, _):
            print("Cloned into \(target.path) on \(branch) at \(hash.prefix(8)).")
        case .diverged:
            print("Cloned into \(target.path).")
        }
    }
}

// MARK: - log

public struct LogCommand: Command {
    public let deviceName: String
    public let count: Int
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String,
                count: Int = CommandParser.defaultLogCount,
                scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.count = count
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        try await RemoteSession.withClient(
            deviceName: deviceName,
            scanTimeout: scanTimeout,
            // `log` never touches a local repository; it only reads the peer's.
            requireGitRepository: false
        ) { client, device in
            let lines = try await client.log(count: count)
            print("Commit log for \(device.name) (last \(count)):")
            print(String(repeating: "-", count: 60))
            if lines.isEmpty {
                print("No commits on the peer.")
            } else {
                lines.forEach { print($0) }
            }
        }
    }
}

// MARK: - status

public struct StatusCommand: Command {
    public let deviceName: String
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String, scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        try await RemoteSession.withClient(
            deviceName: deviceName, scanTimeout: scanTimeout
        ) { client, device in
            let statuses = try await client.status(deviceName: deviceName)
            print("Status vs \(device.name):")
            print(String(repeating: "-", count: 60))
            print(GitClient.formatStatus(statuses))
        }
    }
}

// MARK: - diff

public struct DiffCommand: Command {
    public let deviceName: String
    public var scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout

    public init(deviceName: String, scanTimeout: TimeInterval = CommandParser.defaultConnectTimeout) {
        self.deviceName = deviceName
        self.scanTimeout = scanTimeout
    }

    public func run() async throws {
        let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
        guard repo.isGitRepository() else {
            throw BltGitError.notAGitRepository(path: repo.repoURL.path)
        }

        try await RemoteSession.withClient(
            deviceName: deviceName,
            scanTimeout: scanTimeout,
            repository: repo,
            // `diff` fetches only so it has something to compare against; the
            // user asked for a diff, not a transfer log.
            quiet: true
        ) { client, _ in
            _ = try await client.fetch()

            guard let branchRef = repo.currentBranchRef() else {
                throw BltGitError.protocolViolation("HEAD is detached; check out a branch first")
            }
            let branch = GitNames.shortBranchName(branchRef)
            let trackingRef = GitClient.trackingPrefix + branch

            // The first version ran `git diff HEAD <ref>` without checking that
            // the ref existed and discarded git's stderr, so a peer with no such
            // branch produced the message "No differences found" — the opposite
            // of the truth.
            guard let diff = try repo.diff(against: trackingRef) else {
                print("The peer has no branch named \(branch), so there is nothing to compare.")
                return
            }
            print(diff.isEmpty
                  ? "No differences. \(branch) matches the peer."
                  : diff)
        }
    }
}

// MARK: - devices

public struct DevicesCommand: Command {
    public init() {}

    public func run() async throws {
        let devices = TrustStore.shared.listDevices()
        guard !devices.isEmpty else {
            print("No paired devices.")
            return
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        print("Paired devices:")
        for device in devices {
            let suffix = device.secretData == nil
                ? "  (needs re-pairing: no stored key)"
                : ""
            print("  \(device.name)  \(device.identifier)  paired \(formatter.string(from: device.pairingDate))\(suffix)")
        }
    }
}

// MARK: - unpair

public struct UnpairCommand: Command {
    public let deviceName: String

    public init(deviceName: String) {
        self.deviceName = deviceName
    }

    public func run() async throws {
        // Works off the pairing list, not the radio, so a missing device here is
        // "you never paired with that", not "it is not nearby".
        guard let match = TrustStore.shared.find(matching: deviceName) else {
            throw BltGitError.notPaired(name: deviceName)
        }
        guard let uuid = UUID(uuidString: match.identifier) else {
            throw BltGitError.protocolViolation(
                "stored identifier \"\(match.identifier)\" is not a UUID")
        }
        TrustStore.shared.removeDevice(identifier: uuid)
        print("Unpaired \"\(match.name)\". The next connection will pair again.")
    }
}

// MARK: - help / version

public struct HelpCommand: Command {
    public init() {}
    public func run() async throws { CommandParser.printHelp() }
}

public struct VersionCommand: Command {
    public init() {}
    public func run() async throws { print("bltgit \(VersionInfo.version)") }
}

// MARK: - Error rendering

/// Renders an error for the user.
///
/// `print("Failed: \(error)")` on an `NSError` produces the whole `userInfo`
/// dictionary, which is unreadable; ``BltGitError`` carries a written-out
/// message instead.
public func describe(_ error: Error) -> String {
    switch error {
    case let error as BltGitError:            return error.description
    case let error as StreamError:            return error.description
    case let error as CommandParser.ParseError: return error.description
    default:                                  return (error as NSError).localizedDescription
    }
}
