import Foundation
import Testing
@testable import BltGitKit

/// End-to-end syncs between two repositories, over the in-process transport.
///
/// These are the tests that stand in for having two Macs on a desk. Every layer
/// above the Bluetooth radio is the real one, so a change that breaks the wire
/// format, the negotiation, the packfile handling or the ref updates fails here.
@Suite("Sync simulation: two peers, one repository each")
struct SyncSimulationTests {

    // MARK: - Clone

    @Test("Cloning brings over commits, files and HEAD")
    func cloneFromPeer() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("first", file: "README.md", contents: "hello\n")
        try server.commit("second", file: "src/app.swift", contents: "print(1)\n")
        let serverHead = try #require(server.manager.headCommit())

        // A clone starts from an empty repository, exactly as CloneCommand makes one.
        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)

        let outcome = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { gitClient in
            let (_, outcome) = try await gitClient.pull()
            return outcome
        }

        #expect(outcome == .cloned(branch: "main", to: serverHead))
        #expect(clientManager.headCommit() == serverHead,
                "the clone should sit on the peer's HEAD commit")
        #expect(client.fileContents("README.md") == "hello\n",
                "the working tree should be populated, not just the object store")
        #expect(client.fileContents("src/app.swift") == "print(1)\n",
                "nested paths should be checked out too")
        #expect(client.commitSubjects() == ["second", "first"],
                "the full history should arrive, not only the tip")
        #expect(clientManager.currentBranchRef() == "refs/heads/main",
                "HEAD should be on a branch, not detached")
    }

    @Test("Cloning a repository with several branches checks out the peer's HEAD")
    func cloneChoosesHeadBranch() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        // Several branches, with the peer sitting on one that is neither first
        // alphabetically nor named main. The original code picked the checkout
        // branch with `Dictionary.keys.first(where:)`, so which branch a clone
        // landed on varied between runs.
        let server = try TestRepo(at: temp.path("server"))
        try server.commit("base")
        try server.createBranch("alpha")
        try server.commit("on alpha")
        try server.createBranch("zulu")
        let zuluHead = try server.commit("on zulu")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))

        let outcome = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { gitClient in
            let (_, outcome) = try await gitClient.pull()
            return outcome
        }

        #expect(outcome == .cloned(branch: "zulu", to: zuluHead))
        #expect(clientManager.currentBranchRef() == "refs/heads/zulu")
        #expect(clientManager.headCommit() == zuluHead)
    }

    // MARK: - Pull

    @Test("Pull fast-forwards a branch that is only behind")
    func pullFastForwards() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("one")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }

        // The peer moves ahead by two commits.
        try server.commit("two")
        let serverHead = try server.commit("three", file: "later.txt", contents: "late\n")

        let outcome = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { gitClient in
            let (_, outcome) = try await gitClient.pull()
            return outcome
        }

        #expect(outcome == .fastForwarded(branch: "main", to: serverHead, commits: 2))
        #expect(clientManager.headCommit() == serverHead)
        #expect(client.fileContents("later.txt") == "late\n",
                "a fast-forward should update the working tree")
        #expect(client.commitSubjects() == ["three", "two", "one"])
    }

    @Test("Pull reports being up to date without transferring a pack")
    func pullUpToDate() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("only")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }

        let (result, outcome) = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.pull() }

        #expect(outcome == .upToDate)
        #expect(result.alreadyUpToDate, "nothing should have been downloaded")
        #expect(result.packBytes == 0)
    }

    @Test("Pull refuses to discard local commits and leaves them intact")
    func pullRefusesToDiscardLocalWork() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("shared")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        try client.ensureIdentity()

        // Both sides commit on top of the same base: the branches diverge.
        try server.commit("theirs", file: "theirs.txt", contents: "theirs\n")
        let localHead = try client.commit("mine", file: "mine.txt", contents: "mine\n")

        let outcome = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { gitClient in
            let (_, outcome) = try await gitClient.pull()
            return outcome
        }

        // The old implementation force-set the local ref to the peer's hash and
        // then `git reset --hard`, which orphaned "mine" without a word.
        #expect(outcome == .diverged(branch: "main", ahead: 1, behind: 1))
        #expect(clientManager.headCommit() == localHead,
                "the local branch must not move when the branches have diverged")
        #expect(client.fileContents("mine.txt") == "mine\n",
                "local work must survive a diverged pull")
        #expect(client.commitSubjects().contains("mine"))

        // The peer's commit is still available to merge, in the tracking ref.
        let tracking = try #require(try clientManager.allRefs()["refs/remotes/bltgit/main"])
        #expect(clientManager.hasObject(tracking))
        #expect(client.commitSubjects("refs/remotes/bltgit/main").contains("theirs"))
    }

    @Test("Pull refuses to overwrite uncommitted changes")
    func pullRefusesOverDirtyTree() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("one", file: "shared.txt", contents: "original\n")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }

        try server.commit("two", file: "shared.txt", contents: "updated\n")

        // An edit the user has not committed. `git reset --hard` would erase it.
        try client.writeFile("shared.txt", contents: "work in progress\n")

        await #expect(throws: BltGitError.self) {
            try await PeerSession.run(
                serverRepo: server.manager, clientRepo: clientManager
            ) { try await $0.pull() }
        }
        #expect(client.fileContents("shared.txt") == "work in progress\n",
                "uncommitted work must survive a refused pull")
    }

    // MARK: - Fetch

    @Test("Fetch updates tracking refs and leaves the branch and tree alone")
    func fetchLeavesLocalStateAlone() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("one", file: "shared.txt", contents: "v1\n")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        let localHeadBefore = clientManager.headCommit()

        let serverHead = try server.commit("two", file: "shared.txt", contents: "v2\n")

        let result = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.fetch() }

        #expect(result.updatedTrackingRefs["refs/remotes/bltgit/main"] == serverHead)
        #expect(clientManager.headCommit() == localHeadBefore,
                "fetch must not move the local branch")
        #expect(client.fileContents("shared.txt") == "v1\n",
                "fetch must not touch the working tree")
        #expect(clientManager.hasObject(serverHead),
                "the fetched objects should be in the local store")
    }

    @Test("Fetch does not overwrite the peer's view of us")
    func fetchDoesNotLeakTrackingRefs() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        // Three repositories: B fetches from A, then C fetches from B. If B
        // advertises its own refs/remotes/bltgit/* — which the first version
        // did, because it advertised everything `git show-ref` printed — then
        // C's record of B is silently replaced by B's record of A.
        let a = try TestRepo(at: temp.path("a"))
        try a.commit("from A", file: "a.txt", contents: "a\n")

        let bManager = try RepoManager.initialize(at: temp.path("b"))
        let b = TestRepo(existing: bManager)
        try await PeerSession.run(serverRepo: a.manager, clientRepo: bManager) {
            try await $0.pull()
        }
        try b.ensureIdentity()
        let bHead = try b.commit("from B", file: "b.txt", contents: "b\n")

        let cManager = try RepoManager.initialize(at: temp.path("c"))
        try await PeerSession.run(serverRepo: bManager, clientRepo: cManager) {
            try await $0.pull()
        }

        let cRefs = try cManager.allRefs()
        #expect(cRefs["refs/remotes/bltgit/main"] == bHead,
                "C's tracking ref should record B's tip, not A's")
        #expect(cManager.headCommit() == bHead)
    }

    // MARK: - Push

    @Test("Push sends the current branch to the peer")
    func pushToPeer() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        // Push was the headline bug: `GitClient.push` looked HEAD up in the map
        // from `git show-ref`, which never lists HEAD, so it always reported
        // "Nothing to push (no HEAD)" and sent nothing at all.
        let server = try TestRepo(at: temp.path("server"))
        try server.commit("base", file: "base.txt", contents: "base\n")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        try client.ensureIdentity()

        let pushed = try client.commit("pushed work", file: "new.txt", contents: "new\n")

        let result = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.push() }

        #expect(result.accepted == ["refs/heads/main"], "the peer should accept the branch")
        #expect(result.rejected.isEmpty)
        #expect(result.packBytes > 0, "a pack should actually have been sent")

        #expect(try server.refs()["refs/heads/main"] == pushed,
                "the peer's branch should now point at the pushed commit")
        #expect(server.manager.hasObject(pushed),
                "the pushed objects should be in the peer's store")
        #expect(server.commitSubjects("refs/heads/main").contains("pushed work"))
    }

    @Test("Push into a repository with no commits creates the branch")
    func pushToEmptyPeer() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))   // no commits
        let client = try TestRepo(at: temp.path("client"))
        let head = try client.commit("first ever", file: "x.txt", contents: "x\n")

        let result = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: client.manager
        ) { try await $0.push() }

        #expect(result.accepted == ["refs/heads/main"])
        #expect(try server.refs()["refs/heads/main"] == head)
        #expect(server.commitSubjects("refs/heads/main") == ["first ever"])
    }

    @Test("Push reports nothing to do when the peer already has the commit")
    func pushUpToDate() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("shared")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }

        let result = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.push() }

        #expect(result.alreadyUpToDate)
        #expect(result.packBytes == 0)
    }

    @Test("Push that would discard the peer's commits is refused")
    func pushRefusesNonFastForward() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("shared")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        try client.ensureIdentity()

        // Both sides commit on the same base.
        let serverHead = try server.commit("theirs", file: "theirs.txt", contents: "t\n")
        try client.commit("mine", file: "mine.txt", contents: "m\n")

        // The client has never seen "theirs", so it cannot tell in advance that
        // its push would discard it. The peer is the one that has to refuse —
        // and the first version did not: it called `updateRef` for whatever ref
        // command arrived, making every push an unannounced force-push.
        let result = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.push() }

        #expect(result.accepted.isEmpty)
        #expect(result.rejected.map(\.ref) == ["refs/heads/main"])
        #expect(try server.refs()["refs/heads/main"] == serverHead,
                "the peer's branch must not move when the push is not a fast-forward")
        #expect(server.commitSubjects("refs/heads/main").contains("theirs"))
        #expect(!server.commitSubjects("refs/heads/main").contains("mine"))
    }

    @Test("Push is refused locally when we can already see it would lose commits")
    func pushRefusesNonFastForwardLocally() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("shared")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        try client.ensureIdentity()

        // The peer commits, and the client fetches it — so the client *does*
        // hold the peer's tip and can see the problem before sending anything.
        let serverHead = try server.commit("theirs", file: "theirs.txt", contents: "t\n")
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.fetch()
        }
        try client.commit("mine", file: "mine.txt", contents: "m\n")

        await #expect(throws: BltGitError.nonFastForward(branch: "refs/heads/main")) {
            try await PeerSession.run(
                serverRepo: server.manager, clientRepo: clientManager
            ) { try await $0.push() }
        }
        #expect(try server.refs()["refs/heads/main"] == serverHead)
    }

    // MARK: - Round trip

    @Test("Commits survive a push and a pull back the other way")
    func roundTripBetweenPeers() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let alice = try TestRepo(at: temp.path("alice"))
        try alice.commit("alice 1", file: "shared.txt", contents: "one\n")

        // Bob clones from Alice.
        let bobManager = try RepoManager.initialize(at: temp.path("bob"))
        let bob = TestRepo(existing: bobManager)
        try await PeerSession.run(serverRepo: alice.manager, clientRepo: bobManager) {
            try await $0.pull()
        }
        try bob.ensureIdentity()

        // Bob commits and pushes back to Alice.
        let bobHead = try bob.commit("bob 1", file: "shared.txt", contents: "one\ntwo\n")
        try await PeerSession.run(serverRepo: alice.manager, clientRepo: bobManager) {
            try await $0.push()
        }
        #expect(try alice.refs()["refs/heads/main"] == bobHead)

        // Alice's working tree still holds her old content until she checks out.
        #expect(alice.fileContents("shared.txt") == "one\n")

        // Alice commits on top of Bob's work and Bob pulls it.
        try alice.checkout("main")
        let aliceHead = try alice.commit("alice 2", file: "shared.txt", contents: "one\ntwo\nthree\n")

        let outcome = try await PeerSession.run(
            serverRepo: alice.manager, clientRepo: bobManager
        ) { gitClient in
            let (_, outcome) = try await gitClient.pull()
            return outcome
        }

        #expect(outcome == .fastForwarded(branch: "main", to: aliceHead, commits: 1))
        #expect(bob.fileContents("shared.txt") == "one\ntwo\nthree\n")
        #expect(bob.commitSubjects() == ["alice 2", "bob 1", "alice 1"])
    }

    @Test("A larger history transfers intact")
    func largerHistoryTransfers() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        // Enough commits and enough bytes to span many 60 KB chunks, so chunk
        // sequencing and reassembly are genuinely exercised rather than fitting
        // in a single frame.
        let server = try TestRepo(at: temp.path("server"))
        for index in 1...25 {
            try server.commit("commit \(index)",
                              file: "data/file\(index).txt",
                              contents: Self.incompressibleText(seed: UInt64(index), bytes: 40_000))
        }
        let serverHead = try #require(server.manager.headCommit())

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)

        let result = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.fetch() }

        #expect(result.packBytes > ChunkedTransfer.defaultChunkSize,
                "the pack should be large enough to need several chunks")
        #expect(clientManager.hasObject(serverHead))

        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        #expect(clientManager.headCommit() == serverHead)
        #expect(client.commitSubjects().count == 25)
        #expect(client.fileContents("data/file25.txt")
                == Self.incompressibleText(seed: 25, bytes: 40_000),
                "every byte should survive the chunking round trip")
    }

    /// Deterministic text that does not compress, so a pack built from it is
    /// genuinely large. A repeating string would be packed down to a few KB and
    /// never reach a chunk boundary.
    static func incompressibleText(seed: UInt64, bytes: Int) -> String {
        var state = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var characters = [Character]()
        characters.reserveCapacity(bytes)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        for _ in 0..<bytes {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            characters.append(alphabet[Int((state >> 33) % UInt64(alphabet.count))])
        }
        return String(characters)
    }

    // MARK: - Read-only operations

    @Test("Remote log reads the peer's history without transferring objects")
    func remoteLog() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("oldest")
        try server.commit("middle")
        try server.commit("newest")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))

        let lines = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.log(count: 2) }

        #expect(lines.count == 2, "--count should be honoured by the peer")
        #expect(lines[0].contains("newest"))
        #expect(lines[1].contains("middle"))
        #expect(try clientManager.allRefs().isEmpty,
                "log must not write anything into the local repository")
    }

    @Test("Remote log on an empty repository says so")
    func remoteLogEmptyRepository() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        let clientManager = try RepoManager.initialize(at: temp.path("client"))

        let lines = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.log() }

        #expect(lines == ["(no commits yet)"])
    }

    @Test("Status classifies ahead, behind, diverged, local-only and remote-only")
    func statusClassification() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("base")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        let client = TestRepo(existing: clientManager)
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }
        try client.ensureIdentity()

        // main: identical on both sides.
        // ahead: the client has an extra commit the peer lacks.
        try client.createBranch("ahead")
        try client.commit("ahead 1")
        // local-only: never on the peer at all.
        try client.createBranch("solo")
        try client.commit("solo 1")
        try client.checkout("main")

        // The peer gets "ahead" at the shared base, so the client is ahead of it,
        // plus a branch the client has never seen.
        try server.createBranch("ahead")
        try server.checkout("main")
        try server.createBranch("remote-only")
        try server.commit("remote only 1")
        try server.checkout("main")

        let statuses = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.status(deviceName: "peer") }

        let byBranch = Dictionary(uniqueKeysWithValues: statuses.map { ($0.branch, $0.label) })
        #expect(byBranch["main"] == "up to date")
        #expect(byBranch["ahead"] == "1 commit ahead")
        #expect(byBranch["solo"] == "local only")
        #expect(byBranch["remote-only"] == "remote only (not cloned locally)")
        #expect(statuses.map(\.branch) == statuses.map(\.branch).sorted(),
                "status output should be in a stable order")
    }

    @Test("Status says when the peer has commits we have not fetched")
    func statusDetectsUnfetchedCommits() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        try server.commit("base")

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }

        try server.commit("not yet fetched")

        let statuses = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { try await $0.status(deviceName: "peer") }

        #expect(statuses.first { $0.branch == "main" }?.label
                == "remote has new commits (run bltgit fetch peer)")
    }

    // MARK: - Empty peer

    @Test("Pulling from a peer with no commits leaves the clone empty, not broken")
    func pullFromEmptyPeer() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))   // no commits
        let clientManager = try RepoManager.initialize(at: temp.path("client"))

        let outcome = try await PeerSession.run(
            serverRepo: server.manager, clientRepo: clientManager
        ) { gitClient in
            let (_, outcome) = try await gitClient.pull()
            return outcome
        }

        #expect(outcome == .upToDate)
        #expect(clientManager.headCommit() == nil)
        #expect(try clientManager.allRefs().isEmpty)
    }

    // MARK: - Tags

    @Test("Tags transfer alongside branches")
    func tagsTransfer() async throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let server = try TestRepo(at: temp.path("server"))
        let tagged = try server.commit("release")
        try GitRunner.shared.runChecked(["tag", "v1.0"], in: server.url)

        let clientManager = try RepoManager.initialize(at: temp.path("client"))
        try await PeerSession.run(serverRepo: server.manager, clientRepo: clientManager) {
            try await $0.pull()
        }

        #expect(try clientManager.allRefs()["refs/tags/v1.0"] == tagged,
                "a tag should arrive under its own name, not under the tracking prefix")
    }
}
