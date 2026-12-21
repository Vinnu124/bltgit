import Foundation
import CryptoKit
import Security

/// How bltgit asks the operator questions during pairing.
///
/// Abstracted so pairing can be driven by a test as well as by a terminal; the
/// handshake used to call `readLine()` directly, which made it impossible to
/// exercise at all.
public protocol PairingConsole: Sendable {
    /// Shows `message` to the operator.
    func display(_ message: String)
    /// Asks for the PIN shown on the other device.
    func readPIN(prompt: String) async -> String?
    /// Asks the operator to approve a pairing.
    func confirm(prompt: String) async -> Bool
}

/// Terminal-backed console.
public struct TerminalPairingConsole: PairingConsole {
    public init() {}

    public func display(_ message: String) { print(message) }

    public func readPIN(prompt: String) async -> String? {
        print(prompt)
        return await Self.readLineOffMainThread()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func confirm(prompt: String) async -> Bool {
        print(prompt)
        let answer = await Self.readLineOffMainThread()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return answer == "y" || answer == "yes"
    }

    /// `readLine()` blocks; run it off the cooperative pool so it cannot stall
    /// the Bluetooth RunLoop or starve other tasks.
    private static func readLineOffMainThread() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readLine())
            }
        }
    }
}

/// Establishes that the device on the other end of a stream is the one the user
/// means to sync with.
///
/// ## First connection
///
/// ```text
/// server  displays a 6-digit PIN
/// server -> client   nonce (16 bytes)
/// client  asks the operator for the PIN
/// client -> server   HMAC-SHA256(key: PIN, message: nonce ‖ "bltgit-pair") (32 bytes)
/// server  recomputes and compares in constant time
/// server  asks its operator to approve
/// server -> client   1 byte verdict, then a fresh 32-byte shared secret
/// ```
///
/// Both sides store that secret against the peer's identifier.
///
/// ### Why not the original scheme
///
/// The first version had the *server* send `SHA-256(pin)` and the client check
/// its own guess against it. A 6-digit PIN has a million possible values, so
/// anything that received that hash could recover the PIN by trying all of them
/// — microseconds of work — and then answer "yes, it matches". The PIN
/// therefore authenticated nobody, and the only real gate was the human
/// pressing `y`. Here the PIN never leaves the device that displays it, and the
/// proof is bound to a fresh nonce so it cannot be replayed or precomputed.
///
/// ## Later connections
///
/// Each side challenges the other to prove it holds the stored secret:
///
/// ```text
/// client -> server   clientNonce (16 bytes)
/// server -> client   serverNonce (16 bytes)
/// client -> server   HMAC(secret, serverNonce ‖ "bltgit-client")
/// server -> client   HMAC(secret, clientNonce ‖ "bltgit-server")
/// ```
///
/// The first version's reconnect check was a single byte in which each side
/// *asserted* "I trust you", with nothing to back the assertion: anything that
/// could present a paired device's Bluetooth identifier and send `0x01` skipped
/// pairing entirely.
public final class PairingManager: @unchecked Sendable {

    public static let shared = PairingManager()

    /// Length of the shared secret agreed at pairing.
    public static let secretLength = 32
    /// Length of each challenge nonce.
    public static let nonceLength = 16

    private static let pairingContext = Data("bltgit-pair".utf8)
    private static let clientContext = Data("bltgit-client".utf8)
    private static let serverContext = Data("bltgit-server".utf8)

    private let trustStore: TrustStore
    private let console: PairingConsole

    public init(trustStore: TrustStore = .shared,
                console: PairingConsole = TerminalPairingConsole()) {
        self.trustStore = trustStore
        self.console = console
    }

    /// Authenticates the peer, pairing with it if this is the first connection.
    ///
    /// - Returns: `true` once the peer is trusted for this session.
    /// - Throws: ``BltGitError/pairingAuthenticationFailed`` if a device that
    ///   claims to be paired cannot prove it.
    @discardableResult
    public func performPairing(stream: DataStream,
                               deviceName: String,
                               identifier: UUID,
                               isServer: Bool) async throws -> Bool {
        let storedSecret = trustStore.secret(identifier: identifier)

        // Tell each other whether we think we have paired before. This only
        // decides which branch to take; it grants nothing on its own.
        try await stream.write(data: Data([storedSecret != nil ? 1 : 0]))
        let peerClaim = try await stream.read(count: 1)
        let peerThinksPaired = peerClaim.first == 1

        if let storedSecret, peerThinksPaired {
            try await authenticate(stream: stream,
                                   secret: storedSecret,
                                   deviceName: deviceName,
                                   isServer: isServer)
            console.display("Authenticated \(deviceName) from the stored pairing.")
            return true
        }

        if storedSecret != nil {
            // We hold a secret but the peer does not. It was reset or restored,
            // so our record is stale: drop it and pair again.
            console.display("\(deviceName) no longer has a pairing for this Mac. Pairing again.")
            trustStore.removeDevice(identifier: identifier)
        }

        return try await pair(stream: stream,
                              deviceName: deviceName,
                              identifier: identifier,
                              isServer: isServer)
    }

    // MARK: - Reconnect

    /// Mutual challenge-response over the stored secret.
    private func authenticate(stream: DataStream,
                              secret: Data,
                              deviceName: String,
                              isServer: Bool) async throws {
        let ourNonce = Self.randomBytes(Self.nonceLength)

        // Fixed order on both sides so the two never wait on each other.
        let theirNonce: Data
        if isServer {
            theirNonce = try await stream.read(count: Self.nonceLength)
            try await stream.write(data: ourNonce)
        } else {
            try await stream.write(data: ourNonce)
            theirNonce = try await stream.read(count: Self.nonceLength)
        }

        let ourContext = isServer ? Self.serverContext : Self.clientContext
        let theirContext = isServer ? Self.clientContext : Self.serverContext
        let ourProof = Self.mac(secret: secret, nonce: theirNonce, context: ourContext)
        let expected = Self.mac(secret: secret, nonce: ourNonce, context: theirContext)

        if isServer {
            let theirProof = try await stream.read(count: Self.secretLength)
            guard Self.constantTimeEquals(theirProof, expected) else {
                throw BltGitError.pairingAuthenticationFailed
            }
            try await stream.write(data: ourProof)
        } else {
            try await stream.write(data: ourProof)
            let theirProof = try await stream.read(count: Self.secretLength)
            guard Self.constantTimeEquals(theirProof, expected) else {
                throw BltGitError.pairingAuthenticationFailed
            }
        }
    }

    // MARK: - First pairing

    private func pair(stream: DataStream,
                      deviceName: String,
                      identifier: UUID,
                      isServer: Bool) async throws -> Bool {
        if isServer {
            return try await pairAsServer(stream: stream,
                                          deviceName: deviceName,
                                          identifier: identifier)
        }
        return try await pairAsClient(stream: stream,
                                      deviceName: deviceName,
                                      identifier: identifier)
    }

    private func pairAsServer(stream: DataStream,
                              deviceName: String,
                              identifier: UUID) async throws -> Bool {
        let pin = Self.generatePIN()
        let nonce = Self.randomBytes(Self.nonceLength)

        console.display("""

            Pairing request from \(GitNames.truncatedForLog(deviceName)).
            Enter this PIN on the other Mac: \(pin)
            """)
        try await stream.write(data: nonce)

        let proof = try await stream.read(count: Self.secretLength)
        let expected = Self.mac(secret: Data(pin.utf8), nonce: nonce, context: Self.pairingContext)

        guard Self.constantTimeEquals(proof, expected) else {
            console.display("The other Mac sent the wrong PIN. Pairing refused.")
            try await stream.write(data: Data([0]))
            try await stream.write(data: Data(repeating: 0, count: Self.secretLength))
            return false
        }

        let approved = await console.confirm(
            prompt: "The other Mac entered the PIN correctly. Pair with it? (y/n)")
        guard approved else {
            try await stream.write(data: Data([0]))
            try await stream.write(data: Data(repeating: 0, count: Self.secretLength))
            console.display("Pairing declined.")
            return false
        }

        // Agree a high-entropy secret for future connections. The L2CAP channel
        // is published with `withEncryption: true`, so this is sent over a
        // link-layer-encrypted channel, and the PIN check above establishes that
        // the peer is the device the operator is looking at.
        let secret = Self.randomBytes(Self.secretLength)
        try await stream.write(data: Data([1]))
        try await stream.write(data: secret)

        trustStore.addDevice(identifier: identifier, name: deviceName, secret: secret)
        console.display("Paired with \(GitNames.truncatedForLog(deviceName)).")
        return true
    }

    private func pairAsClient(stream: DataStream,
                              deviceName: String,
                              identifier: UUID) async throws -> Bool {
        let nonce = try await stream.read(count: Self.nonceLength)

        console.display("\nConnecting to \(GitNames.truncatedForLog(deviceName)) for the first time.")
        guard let pin = await console.readPIN(
            prompt: "Enter the PIN shown on \(GitNames.truncatedForLog(deviceName)):"
        ), !pin.isEmpty else {
            console.display("No PIN entered. Pairing cancelled.")
            // Send a proof that cannot match, so the peer's session ends
            // rather than waiting for bytes that never arrive.
            try await stream.write(data: Data(repeating: 0, count: Self.secretLength))
            _ = try? await stream.read(count: 1)
            _ = try? await stream.read(count: Self.secretLength)
            return false
        }

        let proof = Self.mac(secret: Data(pin.utf8), nonce: nonce, context: Self.pairingContext)
        try await stream.write(data: proof)

        console.display("Waiting for confirmation on the other Mac...")
        let verdict = try await stream.read(count: 1)
        let secret = try await stream.read(count: Self.secretLength)

        guard verdict.first == 1 else {
            console.display("The other Mac refused the pairing (wrong PIN, or declined).")
            return false
        }
        guard secret.count == Self.secretLength,
              secret.contains(where: { $0 != 0 }) else {
            throw BltGitError.protocolViolation("the peer sent an unusable pairing secret")
        }

        trustStore.addDevice(identifier: identifier, name: deviceName, secret: secret)
        console.display("Paired with \(GitNames.truncatedForLog(deviceName)).")
        return true
    }

    // MARK: - Crypto helpers

    /// HMAC-SHA256 over `nonce ‖ context`, keyed by `secret`.
    static func mac(secret: Data, nonce: Data, context: Data) -> Data {
        var message = Data()
        message.append(nonce)
        message.append(context)
        let code = HMAC<SHA256>.authenticationCode(
            for: message, using: SymmetricKey(data: secret))
        return Data(code)
    }

    /// Compares two values without leaking where they first differ.
    ///
    /// `Data == Data` short-circuits on the first mismatching byte, which leaks
    /// how much of a guess was correct. Irrelevant for a local comparison of a
    /// 32-byte MAC, but it costs nothing to not have the question come up.
    static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { difference |= a ^ b }
        return difference == 0
    }

    /// A 6-digit PIN.
    ///
    /// `SystemRandomNumberGenerator` is backed by the platform CSPRNG, and
    /// `random(in:)` samples the range without the modulo bias that taking
    /// `% 1_000_000` of a random word would introduce.
    static func generatePIN() -> String {
        String(format: "%06d", Int.random(in: 0..<1_000_000))
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "the system random number generator failed")
        return Data(bytes)
    }
}
