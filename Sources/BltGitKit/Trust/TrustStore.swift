import Foundation

/// A device this machine has paired with.
public struct TrustedDevice: Codable, Equatable, Sendable {
    public let identifier: String
    public let name: String
    public let pairingDate: Date

    /// Base64 of the 32-byte secret agreed when pairing, used to authenticate
    /// the device on later connections.
    ///
    /// Optional so records written by versions before authenticated reconnect
    /// still decode. A record without one cannot be authenticated, so it is
    /// treated as needing to pair again rather than as trusted.
    public let secret: String?

    public init(identifier: String, name: String, pairingDate: Date, secret: String?) {
        self.identifier = identifier
        self.name = name
        self.pairingDate = pairingDate
        self.secret = secret
    }

    /// The pairing secret as raw bytes, if this record has a usable one.
    public var secretData: Data? {
        guard let secret, let data = Data(base64Encoded: secret),
              data.count == PairingManager.secretLength
        else { return nil }
        return data
    }
}

/// Persists the set of paired devices to `~/.config/bltgit/trusted_devices.json`.
public final class TrustStore: @unchecked Sendable {

    public static let shared = TrustStore(
        storeURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/bltgit/trusted_devices.json")
    )

    private let storeURL: URL
    private let lock = NSLock()
    private var devices: [String: TrustedDevice] = [:]

    /// - Parameter storeURL: where the store lives. Tests pass a temp path so
    ///   they never read or write the real one.
    public init(storeURL: URL) {
        self.storeURL = storeURL
        try? FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        load()
    }

    // MARK: - Persistence

    private func load() {
        lock.withLock {
            guard FileManager.default.fileExists(atPath: storeURL.path),
                  let data = try? Data(contentsOf: storeURL),
                  let decoded = try? JSONDecoder().decode([String: TrustedDevice].self, from: data)
            else { return }
            devices = decoded
        }
    }

    /// Writes the store. Caller must hold `lock`.
    private func saveLocked() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(devices) else { return }

        // The file holds pairing secrets, so it is written atomically — a
        // half-written store would make every device look unpaired — and is
        // readable only by its owner. The first version wrote it
        // non-atomically with default permissions.
        try? data.write(to: storeURL, options: [.atomic, .completeFileProtection])
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: storeURL.path)
    }

    // MARK: - Queries

    /// Whether `identifier` is paired *and* has a secret to authenticate with.
    public func isTrusted(identifier: UUID) -> Bool {
        lock.withLock { devices[identifier.uuidString]?.secretData != nil }
    }

    /// The record for `identifier`, if any.
    public func device(identifier: UUID) -> TrustedDevice? {
        lock.withLock { devices[identifier.uuidString] }
    }

    /// The pairing secret for `identifier`, if it has one.
    public func secret(identifier: UUID) -> Data? {
        lock.withLock { devices[identifier.uuidString]?.secretData }
    }

    /// All paired devices, most recently paired first.
    public func listDevices() -> [TrustedDevice] {
        lock.withLock { Array(devices.values).sorted { $0.pairingDate > $1.pairingDate } }
    }

    // MARK: - Mutations

    public func addDevice(identifier: UUID, name: String, secret: Data) {
        lock.withLock {
            devices[identifier.uuidString] = TrustedDevice(
                identifier: identifier.uuidString,
                name: name,
                pairingDate: Date(),
                secret: secret.base64EncodedString())
            saveLocked()
        }
    }

    public func removeDevice(identifier: UUID) {
        lock.withLock {
            devices.removeValue(forKey: identifier.uuidString)
            saveLocked()
        }
    }

    /// Finds a device by name (case-insensitive) or by UUID string.
    public func find(matching query: String) -> TrustedDevice? {
        listDevices().first {
            matchesDeviceIdentity(name: $0.name, identifier: $0.identifier, query: query)
        }
    }
}
