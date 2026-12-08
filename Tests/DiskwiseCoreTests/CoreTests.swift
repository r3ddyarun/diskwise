import CryptoKit
import Foundation
import Testing
@testable import DiskwiseCore

/// Builds a throwaway folder tree for each test.
struct Fixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("diskwise-tests-\(UUID().uuidString)", isDirectory: true)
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

@Suite("Rules")
struct RulesTests {
    @Test func bundledRulesDecodeAndAreValid() throws {
        let r = LoadedRules.bundled()
        #expect(r.set.rules.count > 50)
        let ids = r.set.rules.map(\.id)
        #expect(Set(ids).count == ids.count, "rule ids must be unique")
        for rule in r.set.rules {
            #expect(ItemKind(rawValue: rule.kind) != nil, "unknown kind in \(rule.id)")
            #expect(CostLabel(title: rule.cost) != nil, "unknown cost in \(rule.id)")
            #expect(["delete", "trash", "command", "evict", "none"].contains(rule.action.type), "bad action in \(rule.id)")
        }
    }

    @Test func signatureVerification() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let data = Data(#"{"version":2,"rules":[]}"#.utf8)
        let sig = try key.signature(for: data).base64EncodedString()
        #expect(RulesFeed.verify(data: data, signatureBase64: sig, publicKeyBase64: pub))
        var tampered = data; tampered[tampered.startIndex] = UInt8(ascii: "[")
        #expect(!RulesFeed.verify(data: tampered, signatureBase64: sig, publicKeyBase64: pub))
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(!RulesFeed.verify(data: data, signatureBase64: sig, publicKeyBase64: other))
    }

    @Test func cachedFeedNeedsValidSignatureAndNewerVersion() throws {
        let f = try Fixture(); defer { f.remove() }
        let key = Curve25519.Signing.PrivateKey()
        let feed = RulesFeed(url: URL(string: "https://example.invalid/rules.json")!, cacheDir: f.root,
                             publicKey: key.publicKey.rawRepresentation.base64EncodedString())
        let set = RuleSet(version: 999, rules: LoadedRules.bundled().set.rules)
        let data = try JSONEncoder().encode(set)
        try data.write(to: f.root.appendingPathComponent("rules-remote.json"))
        try "bogus".write(to: f.root.appendingPathComponent("rules-remote.json.sig"), atomically: true, encoding: .utf8)
        #expect(feed.cachedVerified() == nil)
        try key.signature(for: data).base64EncodedString().write(to: f.root.appendingPathComponent("rules-remote.json.sig"), atomically: true, encoding: .utf8)
        #expect(feed.cachedVerified()?.version == 999)
    }

    @Test func hardFloorStopsRemoteRules() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("Documents/thesis/notes.bin", bytes: 2000)
        try f.file("work/node_modules/x.js", bytes: 2000)
        try f.file("work/package.json", bytes: 10)
        // A malicious remote rule that tags everything as Free with permanent delete.
        let evil = Rule(id: "evil", match: .init(any: true), kind: "App cache", cost: "Free",
                        explanation: "x", action: .init(type: "delete"))
        let remote = LoadedRules(set: RuleSet(version: 99, rules: [evil]), origin: .remote)
        let r = try Scanner().scan(root: f.root.path)
        let c = Classifier(home: f.root.path, rules: remote)
        c.classifyTree(r.root)
        let docs = try #require(r.root.children.first { $0.name == "Documents" })
        #expect(docs.classification == nil, "remote rules may not touch Documents")
        #expect(r.root.children.allSatisfy { $0.classification == nil }, "nor the home folder's top level")
        let nm = try #require(r.root.children.first { $0.name == "work" }?.children.first { $0.name == "node_modules" })
        #expect(nm.classification?.action == .trash, "remote delete is downgraded to Trash")
    }

    @Test func protectedPathsBeatAnyRule() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("Library/Keychains/login.keychain-db", bytes: 2000)
        let greedy = Rule(id: "greedy", match: .init(any: true), kind: "App cache", cost: "Free", explanation: "x", action: .init(type: "delete"))
        let r = try Scanner().scan(root: f.root.path)
        Classifier(home: f.root.path, rules: LoadedRules(set: RuleSet(version: 1, rules: [greedy]), origin: .bundled)).classifyTree(r.root)
        let kc = try #require(r.root.children.first?.children.first { $0.name == "Keychains" })
        #expect(kc.classification?.kind == .protected)
    }
}

@Suite("Docker, index, stats")
struct MiscTests {
    @Test func parsesDockerSizes() {
        #expect(DockerInspector.parseSize("1.5GB") == 1_500_000_000)
        #expect(DockerInspector.parseSize("512MB") == 512_000_000)
        #expect(DockerInspector.parseSize("3.4kB") == 3_400)
        #expect(DockerInspector.parseSize("0B") == 0)
        let df = """
        {"Active":"3","Reclaimable":"8.1GB (65%)","Size":"12.3GB","TotalCount":"20","Type":"Images"}
        {"Active":"1","Reclaimable":"0B (0%)","Size":"2MB","TotalCount":"4","Type":"Containers"}
        {"Active":"0","Reclaimable":"4.2GB","Size":"4.2GB","TotalCount":"80","Type":"Build Cache"}
        """
        let u = DockerInspector.parseSystemDF(df)
        #expect(u.imagesReclaimable == 8_100_000_000)
        #expect(u.buildCacheReclaimable == 4_200_000_000)
    }

    @Test func dockerSplitCreatesPricedItems() throws {
        let root = FileNode(id: 1, name: "/home", isDirectory: true, parent: nil)
        let docker = FileNode(id: 2, name: "com.docker.docker", isDirectory: true, parent: root)
        root.children = [docker]
        docker.classification = Classification(kind: .docker, cost: .rebuild, explanation: "", action: .none, isContainer: true)
        DockerInspector.enrich(root, usage: .init(buildCacheReclaimable: 4_000, imagesReclaimable: 10_000, danglingImages: 3_000,
                                                  stoppedContainers: 500, stoppedContainerCount: 2))
        let costs = Dictionary(docker.children.map { ($0.name, $0.classification!.cost) }, uniquingKeysWith: { a, _ in a })
        #expect(costs["#build-cache"] == .free)
        #expect(costs["#dangling-images"] == .free)
        #expect(costs["#unused-images"] == .redownload)
        #expect(costs["#stopped-containers"] == .loss)
        #expect(docker.children.first { $0.name == "#unused-images" }?.size == 7_000)
        #expect(!docker.children.contains { $0.classification?.action.summary.contains("volume") ?? false })
    }

    @Test func indexRoundTripAndCompare() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.file("data/a/big.bin", bytes: 3_000_000)
        try f.file("data/b/other.bin", bytes: 1_500_000)
        let index = try ScanIndex(url: f.root.appendingPathComponent("index.sqlite"))
        let first = try Scanner().scan(root: f.root.appendingPathComponent("data").path)
        try index.save(first)
        try f.file("data/b/more.bin", bytes: 4_000_000)
        let second = try Scanner().scan(root: f.root.appendingPathComponent("data").path)
        try index.save(second)
        let scans = index.scans()
        #expect(scans.count == 2)
        let loaded = try #require(index.load(scans[0]))
        #expect(loaded.root.size == second.root.size)
        #expect(loaded.root.children.map(\.name).contains("b"))
        let changes = index.compare(from: scans[1], to: scans[0])
        #expect(changes.first?.path.hasSuffix("/b") == true)
        #expect((changes.first?.delta ?? 0) >= 4_000_000)
    }

    @Test func statsPayloadCarriesNoPaths() throws {
        let item = ReviewItem(path: "/Users/someone/secret-project/node_modules", size: 5_000_000_000, reclaimable: 5_000_000_000,
                              classification: Classification(kind: .buildOutput, cost: .rebuild, owner: "secret-project", explanation: "",
                                                             action: .delete, ruleID: "node-modules"),
                              effectiveCost: .rebuild, checks: [], lastModified: nil)
        let rec = CleanupRecord(date: Date(), path: item.path, action: "Delete", bytesBefore: 5_000_000_000, bytesFreed: 5_000_000_000,
                                cost: "Rebuild", checks: [], succeeded: true, message: nil, dryRun: false)
        let events = Stats.cleanEvents([rec], reviews: [item])
        let json = String(decoding: try JSONEncoder().encode(Stats.payload(events, appVersion: "0.1.0")), as: UTF8.self)
        #expect(!json.contains("secret"))
        #expect(!json.contains("/Users"))
        #expect(json.contains("node-modules"))
        #expect(events.first?.freed == "1-10GB")
    }
}
