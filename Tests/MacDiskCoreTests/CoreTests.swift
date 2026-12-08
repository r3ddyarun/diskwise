import Foundation
import Testing
@testable import MacDiskCore

/// Builds a throwaway folder tree for each test.
struct Fixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macdisk-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func file(_ rel: String, bytes: Int) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Random bytes so APFS compression can't shrink them.
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        try data.write(to: url)
    }

    func dir(_ rel: String) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(rel), withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Scanner")
struct ScannerTests {
    @Test func rollsUpSizesToRoot() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("a/one.bin", bytes: 400_000)
        try f.file("a/b/two.bin", bytes: 300_000)
        try f.file("c/three.bin", bytes: 200_000)
        let r = try Scanner().scan(root: f.root.path)
        let a = try #require(r.root.children.first { $0.name == "a" })
        #expect(r.root.size >= 900_000)
        #expect(a.size >= 700_000)
        #expect(r.root.size >= a.size + 200_000)
        #expect(r.filesSeen == 3)
    }

    @Test func countsHardlinksOnce() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("store/pkg.bin", bytes: 1_000_000)
        try f.dir("project")
        try FileManager.default.linkItem(at: f.root.appendingPathComponent("store/pkg.bin"),
                                         to: f.root.appendingPathComponent("project/pkg.bin"))
        let r = try Scanner().scan(root: f.root.path)
        #expect(r.root.size < 1_200_000, "hardlinked file must be counted once, got \(r.root.size)")
        #expect(r.root.sharedBytes >= 1_000_000)
    }

    @Test func survivesUnreadableFolder() throws {
        let f = try Fixture(); defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root.appendingPathComponent("locked").path)
            f.remove()
        }
        try f.file("locked/secret.bin", bytes: 10_000)
        try f.file("after/x.bin", bytes: 500_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.root.appendingPathComponent("locked").path)
        let r = try Scanner().scan(root: f.root.path)
        #expect(r.unreadable.count == 1)
        let after = try #require(r.root.children.first { $0.name == "after" })
        #expect(after.parent === r.root, "folders after an unreadable one must stay at the right depth")
        #expect(r.root.size >= 500_000)
    }

    @Test func tracksHiddenBytes() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file(".venv/lib/x.bin", bytes: 300_000)
        try f.file("src/main.bin", bytes: 100_000)
        let r = try Scanner().scan(root: f.root.path)
        #expect(r.root.hiddenBytes >= 300_000)
        #expect(r.root.hiddenBytes < 390_000)
    }
}

@Suite("Classifier")
struct ClassifierTests {
    /// Keeps scan roots alive: nodes hold their parent weakly.
    final class Keep: @unchecked Sendable { var roots: [FileNode] = [] }
    let keep = Keep()

    func scanAndClassify(_ f: Fixture, home: String? = nil) throws -> [FileNode] {
        let r = try Scanner().scan(root: f.root.path)
        keep.roots.append(r.root)
        let c = Classifier(home: home ?? f.root.path)
        c.classifyTree(r.root)
        return c.candidates(in: r.root, minimumSize: 1)
    }

    @Test func tagsProjectBuildOutput() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("web/package.json", bytes: 10)
        try f.file("web/pnpm-lock.yaml", bytes: 10)
        try f.file("web/node_modules/react/index.js", bytes: 50_000)
        try f.file("web/node_modules/react/node_modules/x/i.js", bytes: 10_000)
        try f.file("rs/Cargo.toml", bytes: 10)
        try f.file("rs/target/debug/app", bytes: 80_000)
        try f.file("notrust/target/thing.bin", bytes: 80_000)
        try f.file("py/.venv/pyvenv.cfg", bytes: 10)
        try f.file("py/uv.lock", bytes: 10)
        let found = try scanAndClassify(f)
        // Key by path relative to the scan root (the root node's name is its absolute path).
        let byName = Dictionary(found.map { n in
            ((n.ancestors.dropFirst().map(\.name) + [n.name]).joined(separator: "/"), n)
        }, uniquingKeysWith: { a, _ in a })
        #expect(byName["web/node_modules"]?.classification?.restore == "pnpm install")
        #expect(byName["web/node_modules/react/node_modules"] == nil, "nested node_modules folds into the outer one")
        #expect(byName["rs/target"]?.classification?.kind == .buildOutput)
        #expect(byName["notrust/target"] == nil, "target without Cargo.toml stays untagged")
        #expect(byName["py/.venv"]?.classification?.restore == "uv sync")
    }

    @Test func tagsWorktreeByGitFile() throws {
        let f = try Fixture(); defer { f.remove() }
        try "gitdir: /tmp/main/.git/worktrees/wt\n".write(to: f.root.appendingPathComponent("wt.git"), atomically: true, encoding: .utf8)
        try f.dir("wt")
        try FileManager.default.moveItem(at: f.root.appendingPathComponent("wt.git"), to: f.root.appendingPathComponent("wt/.git"))
        try f.file("wt/src/a.bin", bytes: 1000)
        let found = try scanAndClassify(f)
        #expect(found.first?.classification?.kind == .gitWorktree)
    }

    @Test func honoursCachedirTag() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("somecache/CACHEDIR.TAG", bytes: 43)
        try f.file("somecache/blob.bin", bytes: 1000)
        let found = try scanAndClassify(f)
        #expect(found.first?.classification?.kind == .packageCache)
        #expect(found.first?.classification?.cost == .free)
    }

    @Test func locationRulesMatchHomeRelativePaths() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("Library/Developer/Xcode/DerivedData/App-abc/Build/x.bin", bytes: 2000)
        try f.file("Library/Keychains/login.keychain-db", bytes: 2000)
        try f.file(".cache/huggingface/hub/model.bin", bytes: 2000)
        let found = try scanAndClassify(f)
        let kinds = Set(found.compactMap { $0.classification?.kind })
        #expect(kinds.contains(.xcode))
        #expect(kinds.contains(.protected))
        #expect(kinds.contains(.aiModels))
    }
}

@Suite("Safety")
struct SafetyTests {
    @Test func blocksDirtyWorktreeAndAllowsCleanOne() throws {
        let f = try Fixture(); defer { f.remove() }
        let main = f.root.appendingPathComponent("main").path
        try f.dir("main")
        let git = { (args: [String]) in Shell.run("/usr/bin/git", ["-C", main] + args) }
        _ = git(["init", "-q", "-b", "main"])
        _ = git(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"])
        let wt = f.root.appendingPathComponent("wt").path
        _ = git(["worktree", "add", "-q", wt, "-b", "feature"])

        func review() throws -> ReviewItem {
            let r = try Scanner().scan(root: f.root.path)
            Classifier(home: f.root.path).classifyTree(r.root)
            let node = try #require(r.root.children.first { $0.name == "wt" })
            return SafetyChecker().review(node)
        }

        let clean = try review()
        #expect(clean.classification.kind == .gitWorktree)
        #expect(!clean.isBlocked)
        #expect(clean.checks.contains { $0.check == "Unpushed commits" }, "no remote, so the commit counts as unpushed")

        try "work".write(toFile: wt + "/notes.txt", atomically: true, encoding: .utf8)
        let dirty = try review()
        #expect(dirty.isBlocked)
        #expect(dirty.effectiveCost == .loss)
    }

    @Test func dryRunPlanMatchesRealRun() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("p/package.json", bytes: 10)
        try f.file("p/node_modules/a.js", bytes: 5000)
        let r = try Scanner().scan(root: f.root.path)
        let c = Classifier(home: f.root.path)
        c.classifyTree(r.root)
        let reviews = c.candidates(in: r.root, minimumSize: 1).map { SafetyChecker().review($0) }
        let log = f.root.appendingPathComponent("log.jsonl")
        let cleaner = Cleaner(logURL: log)
        let plan = cleaner.plan(reviews)
        let dry = cleaner.execute(plan, reviews: reviews, dryRun: true)
        #expect(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("p/node_modules").path))
        let real = cleaner.execute(plan, reviews: reviews, dryRun: false)
        #expect(dry.map(\.path) == real.map(\.path))
        let allOK = real.allSatisfy(\.succeeded)
        #expect(allOK)
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("p/node_modules").path))
        #expect(cleaner.history().count == 2)
    }
}
