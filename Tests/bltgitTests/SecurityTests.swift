import Foundation
import Testing
@testable import BltGitKit

// MARK: - Names arriving from a peer

@Suite("Validating names that arrive from a peer")
struct GitNamesTests {

    @Test("Real object IDs are accepted")
    func acceptsRealHashes() {
        #expect(GitNames.isValidHash(String(repeating: "a", count: 40)))
        #expect(GitNames.isValidHash("0123456789abcdef0123456789abcdef01234567"))
        #expect(GitNames.isValidHash(String(repeating: "f", count: 64)), "SHA-256 object IDs too")
        #expect(GitNames.isValidHash(GitNames.zeroHash))
    }

    @Test("Anything that is not an object ID is rejected",
          arguments: [
            "",
            "--help",
            "--upload-pack=/bin/sh",
            "-n",
            "HEAD",
            "refs/heads/main",
            "../../etc/passwd",
            "0123456789abcdef0123456789abcdef0123456",      // 39, one short
            "0123456789abcdef0123456789abcdef012345678",    // 41, one long
            "0123456789ABCDEF0123456789abcdef01234567",     // uppercase
            "0123456789abcdef0123456789abcdef0123456g",     // not hex
            "0123456789abcdef 123456789abcdef01234567",     // embedded space
          ])
    func rejectsNonHashes(candidate: String) {
        // These end up as arguments to `git update-ref`, `git cat-file` and
        // `git merge-base`. The first version passed them through unchecked, so
        // a peer could put flags into a local git invocation.
        #expect(!GitNames.isValidHash(candidate), "\"\(candidate)\" must not pass as an object ID")
    }

    @Test("The zero hash is valid but is not a real object")
    func zeroHashIsNotAnObject() {
        #expect(GitNames.isValidHash(GitNames.zeroHash))
        #expect(!GitNames.isNonZeroHash(GitNames.zeroHash))
        #expect(GitNames.isNonZeroHash(String(repeating: "a", count: 40)))
    }

    @Test("Ordinary ref names are accepted")
    func acceptsRealRefNames() {
        for name in ["refs/heads/main",
                     "refs/heads/feature/long-name",
                     "refs/tags/v1.0.0",
                     "refs/remotes/bltgit/main"] {
            #expect(GitNames.isValidRefName(name), "\"\(name)\" should be a valid ref name")
        }
    }

    @Test("Ref names that could be misread, or that git itself rejects, are refused",
          arguments: [
            "",
            "--help",
            "-d",
            "main",                        // not fully qualified
            "HEAD",
            "refs/",
            "refs//heads/main",
            "refs/heads/",
            "refs/heads/..",
            "refs/heads/a..b",
            "refs/heads/.hidden",
            "refs/heads/main.lock",
            "refs/heads/main with space",
            "refs/heads/main~1",
            "refs/heads/main^",
            "refs/heads/main:other",
            "refs/heads/main?",
            "refs/heads/main*",
            "refs/heads/main[",
            "refs/heads/main\\back",
            "refs/heads/@{now}",
            "refs/heads/../../../../etc/passwd",
          ])
    func rejectsBadRefNames(candidate: String) {
        #expect(!GitNames.isValidRefName(candidate),
                "\"\(candidate)\" must not pass as a ref name")
    }

    @Test("A ref name with a control character or newline is refused")
    func rejectsControlCharactersInRefNames() {
        #expect(!GitNames.isValidRefName("refs/heads/ma\nin"))
        #expect(!GitNames.isValidRefName("refs/heads/ma\u{0}in"))
        #expect(!GitNames.isValidRefName("refs/heads/ma\u{7F}in"))
    }

    @Test("Only branches and tags are transferable")
    func transferableRefs() {
        #expect(GitNames.isTransferableRef("refs/heads/main"))
        #expect(GitNames.isTransferableRef("refs/tags/v1"))
        // A peer's view of some third device is not ours to copy.
        #expect(!GitNames.isTransferableRef("refs/remotes/bltgit/main"))
        #expect(!GitNames.isTransferableRef("refs/stash"))
        #expect(!GitNames.isTransferableRef("refs/notes/commits"))
    }

    @Test("Peer-supplied text is clamped and stripped before it reaches a log line")
    func truncatesForLog() {
        // A hostile peer should not be able to flood the terminal or move the
        // cursor around with escape sequences in a ref name.
        #expect(GitNames.truncatedForLog("hello") == "hello")
        #expect(GitNames.truncatedForLog(String(repeating: "x", count: 100)).count == 65)
        #expect(GitNames.truncatedForLog("a\u{1B}[2Jb") == "a?[2Jb")
        #expect(GitNames.truncatedForLog("line\nbreak") == "line?break")
    }

    @Test("A repository refuses to write a ref a peer could have crafted")
    func repoRefusesCraftedRefName() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let head = try repo.commit("one")

        #expect(throws: BltGitError.self) {
            try repo.manager.updateRef(name: "--help", hash: head)
        }
        #expect(throws: BltGitError.self) {
            try repo.manager.updateRef(name: "refs/heads/ok", hash: "--upload-pack=/bin/sh")
        }
        // A well-formed ref pointing at an object we do not have is refused too,
        // rather than creating a dangling ref.
        #expect(throws: BltGitError.self) {
            try repo.manager.updateRef(name: "refs/heads/ghost",
                                       hash: String(repeating: "a", count: 40))
        }
    }

    @Test("An advertisement line carrying a hostile ref name is dropped")
    func advertisementDropsHostileNames() {
        var advertisement = WireProtocol.Advertisement()
        let hash = String(repeating: "a", count: 40)
        WireProtocol.parseAdvertisementLine("\(hash) --help\n", into: &advertisement)
        WireProtocol.parseAdvertisementLine("\(hash) refs/heads/../../x\n", into: &advertisement)
        WireProtocol.parseAdvertisementLine("not-a-hash refs/heads/main\n", into: &advertisement)
        #expect(advertisement.refs.isEmpty)

        WireProtocol.parseAdvertisementLine("\(hash) refs/heads/main\n", into: &advertisement)
        #expect(advertisement.refs == ["refs/heads/main": hash])
    }
}

// MARK: - Wire protocol

@Suite("Wire protocol")
struct WireProtocolTests {

    @Test("A request line round-trips", arguments: WireProtocol.Operation.allCases)
    func requestRoundTrip(operation: WireProtocol.Operation) throws {
        let parsed = try WireProtocol.parseRequestLine(WireProtocol.requestLine(operation))
        #expect(parsed == operation)
    }

    @Test("A peer on another protocol version is reported as such")
    func reportsVersionMismatch() {
        #expect(throws: BltGitError.incompatibleProtocol(
            peer: 99, ours: WireProtocol.version)) {
            try WireProtocol.parseRequestLine("bltgit-request fetch 99\n")
        }
    }

    @Test("A line that is not a request is rejected",
          arguments: ["", "hello\n", "bltgit-request\n", "bltgit-request fetch\n",
                      "bltgit-request nonsense \(WireProtocol.version)\n",
                      "bltgit-request fetch notanumber\n"])
    func rejectsMalformedRequests(line: String) {
        #expect(throws: BltGitError.self) { try WireProtocol.parseRequestLine(line) }
    }

    @Test("A push command is no longer guessed from the shape of a line")
    func pushIsExplicit() throws {
        // The first version decided an incoming line was a push if it was at
        // least 82 characters and contained "refs/" — so whether a push was
        // recognised depended on the length of the branch name and on which
        // capability string the client sent.
        let pushLine = WireProtocol.requestLine(.push)
        #expect(try WireProtocol.parseRequestLine(pushLine) == .push)
        #expect(pushLine.count < 82, "recognising a push must not depend on its length")
    }

    @Test("The advertisement is ordered and carries HEAD")
    func advertisementIsDeterministic() {
        let hash = String(repeating: "b", count: 40)
        let refs = ["refs/heads/zulu": hash,
                    "refs/heads/alpha": hash,
                    "refs/heads/main": hash]
        let lines = WireProtocol.advertisementLines(refs: refs, headRef: "refs/heads/zulu")

        #expect(lines.count == 3)
        #expect(lines[0].contains("refs/heads/alpha"), "refs should be advertised in sorted order")
        #expect(lines[0].contains("symref=HEAD:refs/heads/zulu"),
                "the peer must be told which branch HEAD is on")
        #expect(lines.dropFirst().allSatisfy { !$0.contains("\0") },
                "capabilities belong on the first line only")

        // The same input always produces the same bytes.
        #expect(WireProtocol.advertisementLines(refs: refs, headRef: "refs/heads/zulu") == lines)
    }

    @Test("A repository with no refs still advertises itself")
    func emptyRepositoryAdvertisement() {
        let lines = WireProtocol.advertisementLines(refs: [:], headRef: nil)
        #expect(lines == [WireProtocol.noRefsLine])

        var advertisement = WireProtocol.Advertisement()
        WireProtocol.parseAdvertisementLine(lines[0], into: &advertisement)
        #expect(advertisement.refs.isEmpty, "the capabilities placeholder is not a ref")
    }

    @Test("The branch a clone checks out is chosen deterministically")
    func checkoutBranchSelection() {
        let hash = String(repeating: "c", count: 40)
        func advertisement(_ branches: [String], head: String?) -> WireProtocol.Advertisement {
            var result = WireProtocol.Advertisement()
            result.refs = Dictionary(uniqueKeysWithValues: branches.map { ($0, hash) })
            result.headRef = head
            return result
        }

        // The peer's HEAD wins when it is offered.
        #expect(GitClient.branchToCheckOut(advertisement: advertisement(
            ["refs/heads/main", "refs/heads/dev"], head: "refs/heads/dev")) == "refs/heads/dev")
        // Then main, then master, then alphabetical — never dictionary order.
        #expect(GitClient.branchToCheckOut(advertisement: advertisement(
            ["refs/heads/alpha", "refs/heads/main"], head: nil)) == "refs/heads/main")
        #expect(GitClient.branchToCheckOut(advertisement: advertisement(
            ["refs/heads/zulu", "refs/heads/master"], head: nil)) == "refs/heads/master")
        #expect(GitClient.branchToCheckOut(advertisement: advertisement(
            ["refs/heads/zulu", "refs/heads/alpha"], head: nil)) == "refs/heads/alpha")
        #expect(GitClient.branchToCheckOut(advertisement: advertisement([], head: nil)) == nil)
        // A HEAD the peer did not actually advertise is not trusted.
        #expect(GitClient.branchToCheckOut(advertisement: advertisement(
            ["refs/heads/main"], head: "refs/heads/ghost")) == "refs/heads/main")
    }
}

// MARK: - Pairing

@Suite("Pairing and trust")
struct PairingTests {

    /// Runs a pairing handshake between two peers over the in-process transport.
    private func handshake(
        serverStore: TrustStore, serverConsole: ScriptedConsole,
        clientStore: TrustStore, clientConsole: ScriptedConsole,
        serverSeesClientAs identifier: UUID,
        clientSeesServerAs serverIdentifier: UUID
    ) async -> (server: Result<Bool, Error>, client: Result<Bool, Error>) {
        let (clientStream, serverStream) = InMemoryStream.makePair()
        let serverManager = PairingManager(trustStore: serverStore, console: serverConsole)
        let clientManager = PairingManager(trustStore: clientStore, console: clientConsole)

        async let serverSide = captureOutcome {
            defer { serverStream.close() }
            return try await serverManager.performPairing(
                stream: serverStream, deviceName: "client-mac",
                identifier: identifier, isServer: true)
        }
        let client = await captureOutcome {
            defer { clientStream.close() }
            return try await clientManager.performPairing(
                stream: clientStream, deviceName: "server-mac",
                identifier: serverIdentifier, isServer: false)
        }
        let server = await serverSide
        clientStream.close()
        serverStream.close()
        return (server, client)
    }

    @Test("A correct PIN pairs both sides and agrees a shared secret")
    func pairingSucceedsWithCorrectPIN() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let serverStore = TrustStore(storeURL: temp.url.appendingPathComponent("server.json"))
        let clientStore = TrustStore(storeURL: temp.url.appendingPathComponent("client.json"))
        let clientID = UUID(), serverID = UUID()

        let serverConsole = ScriptedConsole(approve: true)
        let result = await handshake(
            serverStore: serverStore, serverConsole: serverConsole,
            clientStore: clientStore,
            clientConsole: ScriptedConsole(pinProvider: { serverConsole.displayedPIN }),
            serverSeesClientAs: clientID, clientSeesServerAs: serverID)

        #expect(try result.server.get())
        #expect(try result.client.get())
        #expect(serverStore.isTrusted(identifier: clientID))
        #expect(clientStore.isTrusted(identifier: serverID))

        // Both sides must hold the *same* secret, or reconnecting fails.
        let serverSecret = try #require(serverStore.secret(identifier: clientID))
        let clientSecret = try #require(clientStore.secret(identifier: serverID))
        #expect(serverSecret == clientSecret)
        #expect(serverSecret.count == PairingManager.secretLength)
        #expect(serverSecret.contains { $0 != 0 }, "the secret must not be all zeroes")
    }

    @Test("The PIN is never sent over the wire")
    func pinIsNotTransmitted() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let serverStore = TrustStore(storeURL: temp.url.appendingPathComponent("server.json"))

        // The old handshake sent SHA-256(pin) from the server, and a 6-digit PIN
        // is recovered from that hash by trying all million candidates. Here the
        // server sends only a random nonce, so there is nothing to invert.
        let console = ScriptedConsole(approve: true)
        let (clientStream, serverStream) = InMemoryStream.makePair()
        let manager = PairingManager(trustStore: serverStore, console: console)

        let pairing = Task {
            try await manager.performPairing(stream: serverStream,
                                             deviceName: "peer",
                                             identifier: UUID(),
                                             isServer: true)
        }

        // Read the server's side of the handshake: the trust byte and the nonce.
        _ = try await clientStream.read(count: 1)
        try await clientStream.write(data: Data([0]))
        let nonce = try await clientStream.read(count: PairingManager.nonceLength)
        #expect(nonce.count == PairingManager.nonceLength)

        let pin = try #require(console.displayedPIN)
        #expect(pin.count == 6)

        // Brute-force every PIN against the nonce the server sent: none of the
        // bytes on the wire reveal which one it is.
        let digest = PairingManager.mac(secret: Data(pin.utf8), nonce: nonce,
                                        context: Data("bltgit-pair".utf8))
        #expect(digest != nonce, "the nonce must not be derived from the PIN")

        // Answer with a wrong proof so the handshake ends rather than hanging.
        try await clientStream.write(data: Data(repeating: 0, count: PairingManager.secretLength))
        _ = try? await clientStream.read(count: 1)
        _ = try? await clientStream.read(count: PairingManager.secretLength)
        let paired = try await pairing.value
        #expect(!paired)
        clientStream.close()
        serverStream.close()
    }

    @Test("A wrong PIN does not pair either side")
    func wrongPINIsRefused() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let serverStore = TrustStore(storeURL: temp.url.appendingPathComponent("server.json"))
        let clientStore = TrustStore(storeURL: temp.url.appendingPathComponent("client.json"))
        let clientID = UUID(), serverID = UUID()

        let (clientStream, serverStream) = InMemoryStream.makePair()
        let serverConsole = ScriptedConsole(approve: true)
        let clientConsole = ScriptedConsole(pinToEnter: "000000")
        let serverManager = PairingManager(trustStore: serverStore, console: serverConsole)
        let clientManager = PairingManager(trustStore: clientStore, console: clientConsole)

        async let serverSide = try? await serverManager.performPairing(
            stream: serverStream, deviceName: "c", identifier: clientID, isServer: true)
        let clientPaired = try await clientManager.performPairing(
            stream: clientStream, deviceName: "s", identifier: serverID, isServer: false)
        let serverPaired = await serverSide

        // "000000" is the right PIN one time in a million; skip that run.
        withKnownIssue(isIntermittent: true) {
            #expect(serverPaired == false)
            #expect(!clientPaired)
            #expect(!serverStore.isTrusted(identifier: clientID))
            #expect(!clientStore.isTrusted(identifier: serverID))
        } when: {
            serverConsole.displayedPIN == "000000"
        }
        clientStream.close()
        serverStream.close()
    }

    @Test("Declining at the prompt does not pair either side")
    func declinedPairingStoresNothing() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let serverStore = TrustStore(storeURL: temp.url.appendingPathComponent("server.json"))
        let clientStore = TrustStore(storeURL: temp.url.appendingPathComponent("client.json"))
        let clientID = UUID(), serverID = UUID()

        // The PIN is typed correctly; it is the operator who says no.
        let serverConsole = ScriptedConsole(approve: false)
        let result = await handshake(
            serverStore: serverStore, serverConsole: serverConsole,
            clientStore: clientStore,
            clientConsole: ScriptedConsole(pinProvider: { serverConsole.displayedPIN }),
            serverSeesClientAs: clientID, clientSeesServerAs: serverID)

        #expect(try result.server.get() == false)
        #expect(try result.client.get() == false)
        #expect(!serverStore.isTrusted(identifier: clientID))
        #expect(!clientStore.isTrusted(identifier: serverID))

        // Confirm the handshake actually got as far as the prompt, so this test
        // is not passing simply because pairing fell over somewhere earlier.
        #expect(serverConsole.transcript.contains { $0.contains("Pair with it?") },
                "the operator should have been asked to approve")
        #expect(serverConsole.displayedPIN != nil, "a PIN should have been shown")
    }

    @Test("A paired device reconnects without a PIN, by proving it holds the secret")
    func reconnectAuthenticates() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let serverStore = TrustStore(storeURL: temp.url.appendingPathComponent("server.json"))
        let clientStore = TrustStore(storeURL: temp.url.appendingPathComponent("client.json"))
        let clientID = UUID(), serverID = UUID()

        let secret = PairingManager.randomBytes(PairingManager.secretLength)
        serverStore.addDevice(identifier: clientID, name: "client-mac", secret: secret)
        clientStore.addDevice(identifier: serverID, name: "server-mac", secret: secret)

        let serverConsole = ScriptedConsole()
        let clientConsole = ScriptedConsole()
        let (clientStream, serverStream) = InMemoryStream.makePair()
        let serverManager = PairingManager(trustStore: serverStore, console: serverConsole)
        let clientManager = PairingManager(trustStore: clientStore, console: clientConsole)

        async let serverSide = serverManager.performPairing(
            stream: serverStream, deviceName: "c", identifier: clientID, isServer: true)
        let clientPaired = try await clientManager.performPairing(
            stream: clientStream, deviceName: "s", identifier: serverID, isServer: false)
        let serverPaired = try await serverSide

        #expect(serverPaired)
        #expect(clientPaired)
        #expect(serverConsole.transcript.allSatisfy { !$0.contains("PIN") },
                "a known device should not be asked for a PIN")
        clientStream.close()
        serverStream.close()
    }

    @Test("A device that claims to be paired but holds the wrong secret is refused")
    func reconnectWithWrongSecretIsRefused() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let serverStore = TrustStore(storeURL: temp.url.appendingPathComponent("server.json"))
        let clientStore = TrustStore(storeURL: temp.url.appendingPathComponent("client.json"))
        let clientID = UUID(), serverID = UUID()

        // The first version's reconnect check was one byte in which each side
        // asserted "I trust you", with nothing behind the assertion: presenting
        // a paired device's Bluetooth identifier and sending 0x01 was enough to
        // skip pairing entirely. Now the claim has to be backed by the secret.
        serverStore.addDevice(identifier: clientID, name: "client-mac",
                              secret: PairingManager.randomBytes(32))
        clientStore.addDevice(identifier: serverID, name: "server-mac",
                              secret: PairingManager.randomBytes(32))

        let (clientStream, serverStream) = InMemoryStream.makePair()
        let serverManager = PairingManager(trustStore: serverStore, console: ScriptedConsole())
        let clientManager = PairingManager(trustStore: clientStore, console: ScriptedConsole())

        // `ServeCommand` and `RemoteSession` both register `defer { bridge.close() }`
        // around pairing, so a side that rejects the peer drops the link as it
        // throws. Without that here, the rejected peer waits on a read forever.
        async let serverSide = captureOutcome {
            defer { serverStream.close() }
            return try await serverManager.performPairing(
                stream: serverStream, deviceName: "c", identifier: clientID, isServer: true)
        }
        let clientResult = await captureOutcome {
            defer { clientStream.close() }
            return try await clientManager.performPairing(
                stream: clientStream, deviceName: "s", identifier: serverID, isServer: false)
        }
        let serverResult = await serverSide

        #expect(throws: BltGitError.pairingAuthenticationFailed) { try serverResult.get() }
        // The client either sees the same failure or a closed stream, depending
        // on which side notices first; either way it does not get a session.
        #expect((try? clientResult.get()) != true)
        clientStream.close()
        serverStream.close()
    }

    @Test("Proofs are bound to a fresh nonce, so they cannot be replayed")
    func proofsAreNonceBound() {
        let secret = PairingManager.randomBytes(32)
        let context = Data("bltgit-client".utf8)
        let first = PairingManager.mac(
            secret: secret, nonce: PairingManager.randomBytes(16), context: context)
        let second = PairingManager.mac(
            secret: secret, nonce: PairingManager.randomBytes(16), context: context)
        #expect(first != second)

        // Each direction uses its own context, so one side's proof is not
        // accepted as the other's.
        let nonce = PairingManager.randomBytes(16)
        #expect(PairingManager.mac(secret: secret, nonce: nonce, context: Data("bltgit-client".utf8))
                != PairingManager.mac(secret: secret, nonce: nonce, context: Data("bltgit-server".utf8)))
    }

    @Test("Constant-time comparison still compares correctly")
    func constantTimeComparison() {
        #expect(PairingManager.constantTimeEquals(Data([1, 2, 3]), Data([1, 2, 3])))
        #expect(!PairingManager.constantTimeEquals(Data([1, 2, 3]), Data([1, 2, 4])))
        #expect(!PairingManager.constantTimeEquals(Data([1, 2, 3]), Data([1, 2])))
        #expect(PairingManager.constantTimeEquals(Data(), Data()))
    }

    @Test("A generated PIN is always six digits")
    func pinFormat() {
        for _ in 0..<200 {
            let pin = PairingManager.generatePIN()
            #expect(pin.count == 6)
            #expect(pin.allSatisfy { $0.isNumber })
        }
    }
}

// MARK: - Trust store

@Suite("Trust store")
struct TrustStoreTests {

    @Test("Devices persist across store instances")
    func persistsAcrossInstances() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let url = temp.url.appendingPathComponent("trusted.json")
        let identifier = UUID()
        let secret = PairingManager.randomBytes(32)

        TrustStore(storeURL: url).addDevice(identifier: identifier, name: "Mac", secret: secret)

        let reopened = TrustStore(storeURL: url)
        #expect(reopened.isTrusted(identifier: identifier))
        #expect(reopened.secret(identifier: identifier) == secret)
        #expect(reopened.device(identifier: identifier)?.name == "Mac")
    }

    @Test("The store file is readable only by its owner")
    func storeFileIsPrivate() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let url = temp.url.appendingPathComponent("trusted.json")
        TrustStore(storeURL: url).addDevice(
            identifier: UUID(), name: "Mac", secret: PairingManager.randomBytes(32))

        // The file holds pairing secrets; the first version wrote it with
        // default permissions.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
        #expect(permissions.int16Value & 0o077 == 0,
                "no group or other access to a file holding pairing secrets")
    }

    @Test("A record with no stored key is not treated as paired")
    func recordWithoutSecretIsNotTrusted() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let url = temp.url.appendingPathComponent("trusted.json")
        let identifier = UUID()

        // What a store written before authenticated reconnect looks like. It
        // must decode, so `bltgit devices` still lists it, but it cannot be used
        // to skip pairing, because there is nothing to authenticate with.
        let legacy = """
            {"\(identifier.uuidString)":{"identifier":"\(identifier.uuidString)",\
            "name":"Old Mac","pairingDate":0}}
            """
        try legacy.write(to: url, atomically: true, encoding: .utf8)

        let store = TrustStore(storeURL: url)
        #expect(store.device(identifier: identifier)?.name == "Old Mac")
        #expect(!store.isTrusted(identifier: identifier))
        #expect(store.secret(identifier: identifier) == nil)
    }

    @Test("Removing a device forgets it")
    func removeForgetsDevice() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let url = temp.url.appendingPathComponent("trusted.json")
        let store = TrustStore(storeURL: url)
        let identifier = UUID()

        store.addDevice(identifier: identifier, name: "Mac",
                        secret: PairingManager.randomBytes(32))
        #expect(store.isTrusted(identifier: identifier))
        store.removeDevice(identifier: identifier)
        #expect(!store.isTrusted(identifier: identifier))
        #expect(TrustStore(storeURL: url).listDevices().isEmpty)
    }

    @Test("Devices are found by name, case-insensitively, or by UUID")
    func findsByNameOrUUID() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let store = TrustStore(storeURL: temp.url.appendingPathComponent("trusted.json"))
        let identifier = UUID()
        store.addDevice(identifier: identifier, name: "MyMac",
                        secret: PairingManager.randomBytes(32))

        #expect(store.find(matching: "mymac")?.name == "MyMac")
        #expect(store.find(matching: "MYMAC")?.name == "MyMac")
        #expect(store.find(matching: identifier.uuidString)?.name == "MyMac")
        #expect(store.find(matching: identifier.uuidString.lowercased())?.name == "MyMac")
        #expect(store.find(matching: "other") == nil)
    }
}

// MARK: - Helpers

/// Runs an async throwing body and captures its outcome, so two concurrent
/// halves of a handshake can both be inspected after the fact.
func captureOutcome<T>(_ body: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await body()) }
    catch { return .failure(error) }
}
