import Darwin
import Foundation

public enum CheckSeverity: Int, Codable, Sendable, Comparable {
    case pass = 0, info, warn, block
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct CheckResult: Codable, Sendable, Hashable {
    public var check: String
    public var severity: CheckSeverity
    public var detail: String
}

/// Everything the review sheet needs to know about one selected item before it is removed.
public struct ReviewItem: Codable, Sendable, Identifiable {
    public var id: String { path }
    public var path: String
    public var size: Int64
    /// Bytes deleting it would actually return (hardlinks, clones and snapshot-held blocks excluded).
    public var reclaimable: Int64
    public var classification: Classification
    public var effectiveCost: CostLabel
    public var checks: [CheckResult]
    public var lastModified: Date?

    public var worst: CheckSeverity { checks.map(\.severity).max() ?? .pass }
    public var isBlocked: Bool { worst == .block }
}

/// Runs the safety rules from the proposal on each selected item.
public struct SafetyChecker: Sendable {
    public var recentDays: Int = 7

    public init() {}

    public func review(_ node: FileNode) -> ReviewItem {
        let c = node.classification ?? node.effectiveClassification ?? Classification(
            kind: .unknown, cost: .loss, explanation: "Not recognised; treated as irreplaceable.", action: .trash)
        var cost = c.cost
        var checks: [CheckResult] = []
        let path = node.path

        if !node.isVirtual && !FileManager.default.fileExists(atPath: path) {
            checks.append(.init(check: "Missing", severity: .block, detail: "No longer exists; the scan is out of date. Rescan to refresh."))
        }

        if c.kind == .protected || c.action == .none {
            checks.append(.init(check: "Protected path", severity: .block,
                                detail: c.kind == .protected ? "Diskwise never removes this." : "Information only; remove it from its own app."))
        }

        if c.kind == .gitWorktree || node.markers.contains(".git/") {
            let g = Git.status(at: path)
            if let err = g.error {
                checks.append(.init(check: "Git status", severity: .block, detail: err))
            } else {
                if !g.dirtyFiles.isEmpty {
                    cost = .loss
                    let list = g.dirtyFiles.prefix(5).joined(separator: ", ")
                    checks.append(.init(check: "Uncommitted changes", severity: .block,
                                        detail: "\(g.dirtyFiles.count) changed file(s): \(list)"))
                }
                if g.unpushed > 0 {
                    checks.append(.init(check: "Unpushed commits", severity: .warn,
                                        detail: "\(g.unpushed) commit(s) on \(g.branch ?? "HEAD") not on any remote. Removing the worktree keeps the branch."))
                }
                if g.stashes > 0 {
                    checks.append(.init(check: "Stashes", severity: .info,
                                        detail: "\(g.stashes) stash(es) in the repo; they survive worktree removal."))
                }
                if g.dirtyFiles.isEmpty && g.unpushed == 0 {
                    checks.append(.init(check: "Git status", severity: .pass, detail: "Clean and pushed."))
                }
            }
        }

        if c.kind != .docker, let owner = RunningApps.blockingApp(for: path, kind: c.kind) {
            checks.append(.init(check: "App running", severity: .warn, detail: "Quit \(owner) first."))
        }

        if let m = node.modified, Date().timeIntervalSince(m) < Double(recentDays) * 86_400 {
            checks.append(.init(check: "Recently used", severity: .info,
                                detail: "Changed \(RelativeDateTimeFormatter().localizedString(for: m, relativeTo: Date())); starts unticked."))
        }

        let reclaim: Int64? = node.isVirtual ? node.size
            : c.action == .evict ? nil
            : node.isDirectory ? Reclaim.privateBytes(under: path) : Reclaim.privateBytes(ofFile: path)
        let reclaimable = min(reclaim ?? (node.size - node.sharedBytes), node.size)
        if reclaimable < node.size * 9 / 10 {
            checks.append(.init(check: "Shared blocks", severity: .info,
                                detail: "Frees about \(reclaimable.byteString) of \(node.size.byteString); the rest is hardlinked, cloned or held by a snapshot."))
        }

        if c.kind == .docker {
            checks.append(.init(check: "Docker", severity: .info,
                                detail: "Runs through the docker CLI, so Docker must be running. Volumes are never touched; the disk image may shrink only after Docker reclaims space."))
        }

        if cost == .loss && c.action != .none && c.kind != .protected {
            checks.append(.init(check: "Not regenerable", severity: .warn,
                                detail: "Goes to the Trash and needs typed confirmation."))
        }

        return ReviewItem(path: path, size: node.size, reclaimable: reclaimable, classification: c,
                          effectiveCost: cost, checks: checks, lastModified: node.modified)
    }
}

// MARK: - Git

public struct GitStatus: Sendable {
    public var branch: String?
    public var dirtyFiles: [String] = []
    public var unpushed: Int = 0
    public var stashes: Int = 0
    public var error: String?
}

public enum Git {
    public static func status(at path: String) -> GitStatus {
        var s = GitStatus()
        guard let porcelain = Shell.run("/usr/bin/git", ["-C", path, "status", "--porcelain=v1", "--branch"]) , porcelain.status == 0 else {
            s.error = "git status failed; can't prove this is safe."
            return s
        }
        for line in porcelain.stdout.split(separator: "\n") {
            if line.hasPrefix("## ") {
                let head = line.dropFirst(3)
                s.branch = String(head.split(separator: ".").first ?? Substring(head))
            } else if !line.isEmpty {
                s.dirtyFiles.append(String(line.dropFirst(3)))
            }
        }
        // Commits reachable from HEAD that no remote has.
        if let r = Shell.run("/usr/bin/git", ["-C", path, "rev-list", "--count", "HEAD", "--not", "--remotes"]), r.status == 0 {
            s.unpushed = Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        if let r = Shell.run("/usr/bin/git", ["-C", path, "stash", "list"]), r.status == 0 {
            s.stashes = r.stdout.split(separator: "\n").count
        }
        return s
    }

    /// The main working tree for a linked worktree, so `git worktree remove` can run from there.
    public static func mainWorktree(of path: String) -> String? {
        guard let r = Shell.run("/usr/bin/git", ["-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"]),
              r.status == 0 else { return nil }
        let common = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return (common as NSString).deletingLastPathComponent
    }
}

// MARK: - Running apps

public enum RunningApps {
    static let ownersByPath: [(fragment: String, process: String, display: String)] = [
        ("/Application Support/Cursor", "Cursor", "Cursor"),
        ("/Application Support/Claude", "Claude", "Claude"),
        ("/Application Support/Code", "Code Helper", "VS Code"),
        ("/Application Support/Google/Chrome", "Google Chrome", "Chrome"),
        ("/Application Support/Slack", "Slack", "Slack"),
        ("/Library/Containers/com.docker.docker", "com.docker.backend", "Docker Desktop"),
        ("/Library/Developer/Xcode", "Xcode", "Xcode"),
        ("/Library/Developer/CoreSimulator", "Simulator", "Simulator"),
        ("/.cache/uv", "uv", "a uv process"),
    ]

    public static func runningProcessNames() -> Set<String> {
        guard let r = Shell.run("/bin/ps", ["-Axco", "comm"]), r.status == 0 else { return [] }
        return Set(r.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
    }

    public static func blockingApp(for path: String, kind: ItemKind, running: Set<String>? = nil) -> String? {
        let procs = running ?? runningProcessNames()
        for o in ownersByPath where path.contains(o.fragment) && procs.contains(o.process) {
            return o.display
        }
        return nil
    }
}

// MARK: - Reclaimable bytes

public enum Reclaim {
    /// Private (unshared) allocated bytes of one file: excludes blocks shared with APFS clones
    /// or held by snapshots. Uses ATTR_CMNEXT_PRIVATESIZE, which the kernel reports for APFS.
    public static func privateBytes(ofFile path: String) -> Int64? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buf = [UInt8](repeating: 0, count: 64)
        let rc = buf.withUnsafeMutableBytes { raw in
            getattrlist(path, &list, raw.baseAddress, raw.count,
                        UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
        }
        guard rc == 0 else { return nil }
        return buf.withUnsafeBytes { raw -> Int64 in
            // Layout: u_int32_t length, then off_t private size.
            raw.loadUnaligned(fromByteOffset: 4, as: Int64.self)
        }
    }

    /// Sum of private bytes for every file below a folder, hardlinks counted once.
    /// Returns nil if the folder can't be walked.
    public static func privateBytes(under path: String, limitFiles: Int = 2_000_000) -> Int64? {
        guard let cPath = strdup(path) else { return nil }
        defer { free(cPath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
        defer { fts_close(fts) }
        var total: Int64 = 0
        var n = 0
        while let ent = fts_read(fts) {
            let info = Int32(ent.pointee.fts_info)
            guard info == FTS_F, let st = ent.pointee.fts_statp?.pointee else { continue }
            n += 1
            if n > limitFiles { return nil }
            // A hardlinked file keeps its blocks while another link exists; assume one does.
            if st.st_nlink > 1 { continue }
            let p = String(cString: ent.pointee.fts_path)
            total += privateBytes(ofFile: p) ?? Int64(st.st_blocks) * 512
        }
        return total
    }
}

// MARK: - Shell

public enum Shell {
    public struct Output: Sendable { public var status: Int32; public var stdout: String; public var stderr: String }

    /// Runs a command with a timeout. Returns nil if it couldn't start.
    @discardableResult
    public static func run(_ exe: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 60) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var env = ProcessInfo.processInfo.environment
        // GUI apps get a minimal PATH; add the usual tool locations so `env docker` etc. resolve.
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.cargo/bin",
                       NSHomeDirectory() + "/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
                       env["PATH"] ?? ""].joined(separator: ":")
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        // Drain pipes while waiting so large outputs don't deadlock.
        let o = DataBox(), e = DataBox()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { o.data = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { e.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        group.wait()
        return Output(status: p.terminationStatus,
                      stdout: String(decoding: o.data, as: UTF8.self),
                      stderr: String(decoding: e.data, as: UTF8.self))
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }
}
