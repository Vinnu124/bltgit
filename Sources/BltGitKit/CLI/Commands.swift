import Foundation
import CoreBluetooth

func matchesDeviceIdentity(name: String, identifier: String, query: String) -> Bool {
    let normalizedQuery = query.lowercased()
    return name.lowercased() == normalizedQuery || identifier.lowercased() == normalizedQuery
}

func matchesDiscoveredDevice(_ device: DiscoveredDevice, query: String) -> Bool {
    matchesDeviceIdentity(
        name: device.name,
        identifier: device.peripheral.identifier.uuidString,
        query: query
    )
}

func resolveDiscoveredDevice(from devices: [DiscoveredDevice], matching query: String) -> DiscoveredDevice? {
    devices.first(where: { matchesDiscoveredDevice($0, query: query) })
}

@MainActor
protocol Command {
    func run() async throws
}

// MARK: - serve

struct ServeCommand: Command {
    /// Directory to serve. Defaults to the current directory.
    var path: String = FileManager.default.currentDirectoryPath

    func run() async throws {
        let expanded = (path as NSString).expandingTildeInPath
        let repo = try RepoManager(path: expanded)

        guard repo.isGitRepository() else {
            print("Not a git repository: \(repo.repoURL.path)")
            print("Run 'bltgit serve <path>' against a repo, or 'git init' there first.")
            return
        }

        print("Serving repo at \(repo.repoURL.path)...")
        
        let advertiser = Advertiser()
        advertiser.onChannelOpened = { channel in
            print("New connection from \(channel.peer.identifier)")
            Task {
                let bridge = L2CAPServer().handle(channel: channel)
                // Guarantee close() is called even when an error propagates.
                defer { bridge.close() }
                do {
                    let paired = try await PairingManager.shared.performPairing(
                        bridge: bridge,
                        deviceName: "Unknown",
                        identifier: channel.peer.identifier,
                        isServer: true
                    )
                    if paired {
                        let gitServer = GitServer(bridge: bridge, repo: repo)
                        try await gitServer.pull()
                    } else {
                        print("Pairing failed or rejected.")
                    }
                } catch {
                    print("Connection error from \(channel.peer.identifier): \(error)")
                }
            }
        }
        
        advertiser.onError = { error in
            print("Bluetooth error: \(error)")
        }
        
        advertiser.startAdvertising()

        // Keep the server alive indefinitely.
        try? await Task.sleep(nanoseconds: UInt64.max)
    }
}

// MARK: - discover

struct DiscoverCommand: Command {
    /// How long to scan before reporting results.
    var timeout: TimeInterval = 10.0

    func run() async throws {
        print("Scanning for nearby bltgit devices (\(Int(timeout))s)...")
        let scanner = Scanner()
        let devices = try await scanner.scan(timeout: timeout)
        if devices.isEmpty {
            print("No bltgit devices found nearby.")
        } else {
            for device in devices {
                print("Found: \(device.name) (\(device.peripheral.identifier))  RSSI: \(device.rssi) dBm")
            }
        }
    }
}

// MARK: - ping

struct PingCommand: Command {
    let deviceName: String

    func run() async throws {
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            print("Ping success: paired and connected to \(device.name) (\(device.peripheral.identifier)).")
        } else {
            print("Ping failed: pairing was rejected.")
        }
    }
}

// MARK: - pull

struct PullCommand: Command {
    let deviceName: String

    func run() async throws {
        let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            try await GitClient(bridge: bridge, repo: repo).pull()
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - fetch

struct FetchCommand: Command {
    let deviceName: String

    func run() async throws {
        let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            try await GitClient(bridge: bridge, repo: repo).fetch()
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - push

struct PushCommand: Command {
    let deviceName: String

    func run() async throws {
        let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            try await GitClient(bridge: bridge, repo: repo).push()
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - log

struct LogCommand: Command {
    let deviceName: String
    let count: Int

    func run() async throws {
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            // GitClient.log() doesn't touch the local repo, but the initialiser requires one.
            // We use the current directory; it doesn't need to be a valid git repo.
            let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
            print("Commit log for \(device.name) (last \(count)):")
            print(String(repeating: "-", count: 60))
            try await GitClient(bridge: bridge, repo: repo).log(count: count)
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - status

struct StatusCommand: Command {
    let deviceName: String

    func run() async throws {
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
            print("Status vs \(device.name):")
            print(String(repeating: "-", count: 60))
            try await GitClient(bridge: bridge, repo: repo).status(deviceName: deviceName)
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - diff

struct DiffCommand: Command {
    let deviceName: String

    func run() async throws {
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            let repo = try RepoManager(path: FileManager.default.currentDirectoryPath)
            // Fetch the latest commits silently
            try await GitClient(bridge: bridge, repo: repo).fetch(silent: true)
            
            let branch = repo.currentBranch()
            let shortBranch = branch.hasPrefix("refs/heads/") ? String(branch.dropFirst("refs/heads/".count)) : branch
            let remoteRef = "refs/remotes/bltgit/\(shortBranch)"
            
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["diff", "HEAD", remoteRef]
            process.currentDirectoryURL = repo.repoURL
            
            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = Pipe()
            
            try process.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            
            if let string = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty {
                print(string)
            } else {
                print("No differences found. Local HEAD is up to date with remote.")
            }
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - clone

struct CloneCommand: Command {
    let deviceName: String
    let directory: String
    
    func run() async throws {
        let repo = try RepoManager.initialize(at: directory)
        print("Scanning for \(deviceName)...")
        let devices = try await Scanner().scan()

        guard let device = resolveDiscoveredDevice(from: devices, matching: deviceName) else {
            print("Device not found. Make sure 'bltgit serve' is running on \(deviceName).")
            return
        }

        print("Connecting to \(device.name)...")
        let bridge = try await L2CAPClient().connect(to: device)
        defer { bridge.close() }

        let paired = try await PairingManager.shared.performPairing(
            bridge: bridge,
            deviceName: device.name,
            identifier: device.peripheral.identifier,
            isServer: false
        )

        if paired {
            try await GitClient(bridge: bridge, repo: repo).pull()
        } else {
            print("Pairing failed.")
        }
    }
}

// MARK: - devices

struct DevicesCommand: Command {
    func run() async throws {
        let devices = TrustStore.shared.listDevices()
        if devices.isEmpty {
            print("No trusted devices.")
        } else {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            print("Trusted devices:")
            for device in devices {
                print("  • \(device.name) (\(device.identifier)) — paired \(formatter.string(from: device.pairingDate))")
            }
        }
    }
}

// MARK: - unpair

struct UnpairCommand: Command {
    let deviceName: String

    func run() async throws {
        let devices = TrustStore.shared.listDevices()

        // Match by name (case-insensitive) or raw UUID string.
        guard let match = devices.first(where: {
            matchesDeviceIdentity(name: $0.name, identifier: $0.identifier, query: deviceName)
        }) else {
            print("No trusted device named \"\(deviceName)\".")
            print("Run 'bltgit devices' to see the list of trusted devices.")
            return
        }

        guard let uuid = UUID(uuidString: match.identifier) else {
            print("Internal error: stored identifier \"\(match.identifier)\" is not a valid UUID.")
            return
        }

        TrustStore.shared.removeDevice(identifier: uuid)
        print("Unpaired \"\(match.name)\". The next connection will require PIN confirmation.")
    }
}

// MARK: - help

struct HelpCommand: Command {
    func run() async throws {
        CommandParser.printHelp()
    }
}

// MARK: - version

struct VersionCommand: Command {
    static let version = "0.1.0"

    func run() async throws {
        print("bltgit \(Self.version)")
    }
}
