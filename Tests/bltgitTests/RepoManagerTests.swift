import Foundation
import Testing
@testable import BltGitKit

@Suite("Repository handling")
struct RepoManagerTests {

    // MARK: - Initialising

    @Test("Initialising creates the directory and the repository")
    func initializeCreatesRepository() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let repo = try RepoManager.initialize(at: temp.path("new"))
        #expect(FileManager.default.fileExists(atPath: temp.path("new")))
        #expect(repo.isGitRepository())
        #expect(FileManager.default.fileExists(atPath: repo.repoURL.appendingPathComponent(".git").path))
    }

    @Test("Initialising refuses a directory that already has something in it")
    func initializeRefusesNonEmptyDirectory() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        // `git init` used to run unconditionally with its exit status ignored,
        // so cloning into a populated directory initialised over the top of it
        // and the subsequent `reset --hard` deleted what was there.
        let occupied = temp.path("occupied")
        try FileManager.default.createDirectory(atPath: occupied, withIntermediateDirectories: true)
        try "important".write(toFile: occupied + "/keep.txt", atomically: true, encoding: .utf8)

        #expect(throws: BltGitError.targetDirectoryNotEmpty(path: occupied)) {
            try RepoManager.initialize(at: occupied)
        }
        #expect(FileManager.default.fileExists(atPath: occupied + "/keep.txt"),
                "the existing file must still be there")
    }

    @Test("Initialising an existing repository is accepted and leaves it alone")
    func initializeExistingRepositoryIsIdempotent() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let repo = try TestRepo(at: temp.path("repo"))
        let head = try repo.commit("one")

        let reopened = try RepoManager.initialize(at: temp.path("repo"))
        #expect(reopened.headCommit() == head, "re-initialising must not discard history")
    }

    @Test("A stray .DS_Store does not count as a non-empty directory")
    func ignoresDSStore() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let target = temp.path("target")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try "".write(toFile: target + "/.DS_Store", atomically: true, encoding: .utf8)

        let repo = try RepoManager.initialize(at: target)
        #expect(repo.isGitRepository())
    }

    // MARK: - Shape

    @Test("A plain directory is not a repository")
    func plainDirectoryIsNotARepository() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        #expect(!(try RepoManager(path: temp.path("missing")).isGitRepository()),
                "a path that does not exist is not a repository")

        // `git rev-parse` walks up to parent directories, so a plain directory
        // only reads as "not a repository" when nothing above it is one either.
        if try !RepoManager(path: temp.url.path).isGitRepository() {
            let plain = temp.path("plain")
            try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
            #expect(!(try RepoManager(path: plain).isGitRepository()))
        }
    }

    @Test("The git directory is resolved rather than assumed to be .git")
    func resolvesGitDirectory() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))

        // `applyPack` used to hand-move packs into `<repo>/.git/objects/pack`,
        // which is the wrong place for a bare repository or a linked worktree.
        let gitDir = try repo.manager.gitDirectory()
        #expect(gitDir.lastPathComponent == ".git")
        #expect(FileManager.default.fileExists(atPath: gitDir.path))
    }

    @Test("A bare repository is handled, including importing a pack into it")
    func supportsBareRepository() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let source = try TestRepo(at: temp.path("source"))
        let head = try source.commit("one")

        let barePath = temp.path("bare.git")
        try FileManager.default.createDirectory(atPath: barePath, withIntermediateDirectories: true)
        try GitRunner.shared.runChecked(["init", "--bare", "--quiet"],
                                        in: URL(fileURLWithPath: barePath))
        let bare = try RepoManager(path: barePath)
        #expect(bare.isGitRepository())

        // There is no `<repo>/.git` here at all, so the old move-the-files-by-hand
        // approach would have put the pack somewhere git never looks.
        let pack = try source.manager.generatePack(wants: [head], haves: [])
        try bare.applyPack(data: pack)
        #expect(bare.hasObject(head), "the imported object should be visible to git")

        try bare.updateRef(name: "refs/heads/main", hash: head)
        #expect(try bare.allRefs()["refs/heads/main"] == head)
    }

    // MARK: - Refs

    @Test("A fresh repository has no refs and no HEAD commit")
    func freshRepositoryIsEmpty() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try RepoManager.initialize(at: temp.path("empty"))

        // `git show-ref` exits 1 with no output here, which is normal rather
        // than an error.
        #expect(try repo.allRefs().isEmpty)
        #expect(repo.headCommit() == nil)
        #expect(try repo.advertisableRefs().isEmpty)
    }

    @Test("HEAD resolves to a commit, which show-ref never reported")
    func headCommitResolves() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let head = try repo.commit("one")

        #expect(repo.manager.headCommit() == head)
        #expect(repo.manager.currentBranchRef() == "refs/heads/main")
        // The cause of the push bug: HEAD is not in `git show-ref` output, so
        // looking it up in that map always came back empty.
        #expect(try repo.manager.allRefs()["HEAD"] == nil)
    }

    @Test("A detached HEAD reports no branch rather than pretending it is main")
    func detachedHeadHasNoBranch() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let first = try repo.commit("one")
        try repo.commit("two")
        try GitRunner.shared.runChecked(["checkout", "--quiet", "--detach", first], in: repo.url)

        // The old fallback returned "refs/heads/main" for a detached HEAD, which
        // made push target a branch the user was not on.
        #expect(repo.manager.currentBranchRef() == nil)
        #expect(repo.manager.headCommit() == first)
    }

    @Test("Only branches and tags are advertised to a peer")
    func advertisableRefsExcludeTracking() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let head = try repo.commit("one")

        try repo.manager.updateRef(name: "refs/tags/v1", hash: head)
        try repo.manager.updateRef(name: "refs/remotes/bltgit/main", hash: head)
        try repo.manager.updateRef(name: "refs/notes/commits", hash: head)

        let advertised = try repo.manager.advertisableRefs()
        #expect(advertised.keys.sorted() == ["refs/heads/main", "refs/tags/v1"])
        #expect(advertised["refs/remotes/bltgit/main"] == nil,
                "our view of another device is not ours to hand on")
    }

    @Test("Deleting a ref removes it")
    func deleteRef() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let head = try repo.commit("one")

        try repo.manager.updateRef(name: "refs/heads/temp", hash: head)
        #expect(try repo.manager.allRefs()["refs/heads/temp"] == head)
        try repo.manager.deleteRef(name: "refs/heads/temp")
        #expect(try repo.manager.allRefs()["refs/heads/temp"] == nil)
    }

    // MARK: - Working tree

    @Test("Uncommitted changes are detected")
    func detectsUncommittedChanges() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one", file: "f.txt", contents: "a\n")

        #expect(!repo.manager.hasUncommittedChanges())
        try repo.writeFile("f.txt", contents: "edited\n")
        #expect(repo.manager.hasUncommittedChanges())
    }

    @Test("Checkout refuses a dirty tree unless told otherwise")
    func checkoutGuardsDirtyTree() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one", file: "f.txt", contents: "committed\n")
        try repo.writeFile("f.txt", contents: "uncommitted\n")

        #expect(throws: BltGitError.workingTreeDirty(path: repo.path)) {
            try repo.manager.checkout()
        }
        #expect(repo.fileContents("f.txt") == "uncommitted\n", "the edit should still be there")

        try repo.manager.checkout(allowDiscardingChanges: true)
        #expect(repo.fileContents("f.txt") == "committed\n", "an explicit reset does discard it")
    }

    // MARK: - Ancestry

    @Test("Ancestry and commit counts are reported correctly")
    func ancestryQueries() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let first = try repo.commit("one")
        let second = try repo.commit("two")
        let third = try repo.commit("three")

        #expect(repo.manager.isAncestor(first, of: third))
        #expect(repo.manager.isAncestor(first, of: first), "a commit is its own ancestor")
        #expect(!repo.manager.isAncestor(third, of: first))
        #expect(repo.manager.revListCount(from: first, to: third) == 2)
        #expect(repo.manager.revListCount(from: third, to: first) == 0)
        #expect(repo.manager.revListCount(from: first, to: second) == 1)
    }

    @Test("Fast-forward checks cover new, unchanged, advanced and diverged branches")
    func fastForwardChecks() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let first = try repo.commit("one")
        let second = try repo.commit("two")

        // A branch that does not exist can be created at anything we hold.
        #expect(try repo.manager.isFastForward(branch: "refs/heads/new", to: second))

        try repo.manager.updateRef(name: "refs/heads/at-first", hash: first)
        #expect(try repo.manager.isFastForward(branch: "refs/heads/at-first", to: second))
        #expect(try repo.manager.isFastForward(branch: "refs/heads/at-first", to: first),
                "no movement is a fast-forward")

        try repo.manager.updateRef(name: "refs/heads/at-second", hash: second)
        #expect(!(try repo.manager.isFastForward(branch: "refs/heads/at-second", to: first)),
                "moving a branch backwards would orphan commits")
    }

    @Test("Object presence is reported accurately")
    func hasObject() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let head = try repo.commit("one")

        #expect(repo.manager.hasObject(head))
        #expect(!repo.manager.hasObject(String(repeating: "a", count: 40)))
        #expect(!repo.manager.hasObject("not-a-hash"), "junk should not reach git at all")
    }

    // MARK: - Packs

    @Test("An empty pack is refused rather than handed to git")
    func refusesEmptyPack() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        #expect(throws: BltGitError.self) { try repo.manager.applyPack(data: Data()) }
    }

    @Test("A pack of junk bytes is reported as a git failure, not a crash")
    func refusesCorruptPack() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one")

        #expect(throws: BltGitError.self) {
            try repo.manager.applyPack(data: Data(repeating: 0xFF, count: 1024))
        }
        // A rejected pack must leave the repository usable.
        #expect(repo.manager.isGitRepository())
        #expect(repo.manager.headCommit() != nil)
    }

    @Test("Generating a pack with no wants produces nothing rather than erroring")
    func emptyWantsProducesEmptyPack() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one")
        #expect(try repo.manager.generatePack(wants: [], haves: []).isEmpty)
    }

    @Test("Generating a pack rejects a want that is not an object ID")
    func rejectsBadWant() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one")
        #expect(throws: BltGitError.self) {
            try repo.manager.generatePack(wants: ["--all"], haves: [])
        }
    }

    @Test("Haves narrow a pack to just the new commits")
    func havesNarrowThePack() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        let filler = SyncSimulationTests.incompressibleText(seed: 1, bytes: 60_000)
        let first = try repo.commit("one", file: "big.txt", contents: filler)
        let second = try repo.commit("two", file: "small.txt", contents: "small\n")

        let full = try repo.manager.generatePack(wants: [second], haves: [])
        let incremental = try repo.manager.generatePack(wants: [second], haves: [first])
        #expect(incremental.count < full.count,
                "a pack built against a known base should be much smaller")
    }

    // MARK: - Diff

    @Test("Diffing against a ref that does not exist reports nothing to compare")
    func diffAgainstMissingRef() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one")

        // The old `diff` ran `git diff HEAD <ref>` without checking, threw away
        // stderr, and then printed "No differences found" — the opposite of what
        // had happened.
        #expect(try repo.manager.diff(against: "refs/remotes/bltgit/nope") == nil)
    }

    @Test("Diffing against a real ref shows the changes")
    func diffAgainstRealRef() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one", file: "f.txt", contents: "before\n")
        let second = try repo.commit("two", file: "f.txt", contents: "after\n")
        try GitRunner.shared.runChecked(["checkout", "--quiet", "HEAD~1"], in: repo.url)
        try repo.manager.updateRef(name: "refs/remotes/bltgit/main", hash: second)

        let diff = try #require(try repo.manager.diff(against: "refs/remotes/bltgit/main"))
        #expect(diff.contains("-before"))
        #expect(diff.contains("+after"))
    }

    // MARK: - Log

    @Test("Log honours its count and is empty for a fresh repository")
    func gitLog() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }

        let empty = try RepoManager.initialize(at: temp.path("empty"))
        #expect(try empty.gitLog().isEmpty)

        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("one")
        try repo.commit("two")
        try repo.commit("three")

        #expect(try repo.manager.gitLog().count == 3)
        #expect(try repo.manager.gitLog(maxCount: 2).count == 2)
        #expect(try repo.manager.gitLog(maxCount: 1).first?.contains("three") == true)
    }

    @Test("Negotiation offers commits from every branch, not just HEAD")
    func recentCommitsCoversAllBranches() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        try repo.commit("on main")
        try repo.createBranch("side")
        let sideHead = try repo.commit("on side")
        try repo.checkout("main")

        // `rev-list HEAD` would miss the other branch's tip, so a peer could not
        // find a common base for a branch we are not standing on.
        #expect(try repo.manager.recentCommits().contains(sideHead))
    }
}

// MARK: - Git runner

@Suite("Git runner")
struct GitRunnerTests {

    @Test("A failing command reports its status and message instead of looking fine")
    func reportsFailure() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))

        let result = try GitRunner.shared.run(["rev-parse", "--verify", "nope"], in: repo.url)
        #expect(!result.succeeded)
        #expect(result.status != 0)

        #expect(throws: BltGitError.self) {
            try GitRunner.shared.runChecked(["rev-parse", "--verify", "nope"], in: repo.url)
        }
    }

    @Test("A large amount of output on both pipes does not deadlock")
    func drainsBothPipes() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        for index in 1...150 {
            try repo.commit("commit number \(index) with a reasonably long subject line")
        }

        // Reading stdout to EOF and only then reading stderr deadlocks whenever
        // git fills the 64 KB stderr buffer first: it blocks writing stderr, so
        // it never closes stdout, so the read of stdout never returns.
        let result = try GitRunner.shared.run(
            ["log", "--pretty=format:%H %s", "HEAD"], in: repo.url)
        #expect(result.succeeded)
        #expect(result.lines.count == 150)
        #expect(result.standardOutput.count > 8_000)
    }

    @Test("A predicate command answers rather than throwing")
    func predicateCommands() throws {
        let temp = try TempDirectory()
        defer { temp.cleanup() }
        let repo = try TestRepo(at: temp.path("repo"))
        #expect(GitRunner.shared.succeeds(["rev-parse", "--git-dir"], in: repo.url))
        #expect(!GitRunner.shared.succeeds(["rev-parse", "--verify", "nope"], in: repo.url))
    }

    @Test("git is located on PATH")
    func locatesGit() {
        #expect(FileManager.default.isExecutableFile(atPath: GitRunner.shared.executable.path))
    }
}
