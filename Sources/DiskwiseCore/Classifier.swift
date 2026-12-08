import Foundation

/// Tags folders with a kind and a cost label. Rules come from `rules.json` (or the signed
/// remote feed); protected paths, git worktrees and the remote-rule floor are enforced here
/// in code. Anything unmatched stays untagged rather than guessed.
public struct Classifier: Sendable {
    public let home: String
    public let rules: LoadedRules
    public var now = Date()

    /// Rule paths with "~" expanded once, indexed like `rules.set.rules`.
    let expanded: [(path: String?, childOf: String?, under: String?, notUnder: String?)]

    public init(home: String = NSHomeDirectory(), rules: LoadedRules = .bundled()) {
        let h = (home as NSString).standardizingPath
        self.home = h
        self.rules = rules
        func exp(_ p: String?) -> String? {
            guard let p else { return nil }
            return p == "~" ? h : (p.hasPrefix("~/") ? h + "/" + p.dropFirst(2) : p)
        }
        expanded = rules.set.rules.map { r in (exp(r.match.path), exp(r.match.childOf), exp(r.match.under), exp(r.match.notUnder)) }
    }

    /// Classifies every node below `root`. Once a folder is tagged its subtree is not
    /// classified again, unless the rule marks it a container (app data, Docker).
    public func classifyTree(_ root: FileNode) {
        // Paths are built once per node on the way down instead of re-walking parents.
        func visit(_ node: FileNode, path: String, parentPath: String?) {
            if let c = classify(node, path: path, parentPath: parentPath) {
                node.classification = c
                if !c.isContainer { return }
            } else if !node.isDirectory { return }
            for child in node.children {
                visit(child, path: path.hasSuffix("/") ? path + child.name : path + "/" + child.name, parentPath: path)
            }
        }
        visit(root, path: root.path, parentPath: root.parent?.path)
    }

    /// Top-most classified items, largest first, plus classified items inside containers.
    public func candidates(in root: FileNode, minimumSize: Int64 = 1_000_000) -> [FileNode] {
        var out: [FileNode] = []
        root.walk { node in
            if let c = node.classification {
                if node.size >= minimumSize { out.append(node) }
                return c.isContainer
            }
            return true
        }
        return out.sorted { $0.size > $1.size }
    }

    public func relative(_ path: String) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~/" + path.dropFirst(home.count + 1) : path
    }

    func expand(_ p: String) -> String {
        p == "~" ? home : (p.hasPrefix("~/") ? home + "/" + p.dropFirst(2) : p)
    }

    // MARK: - Classification

    public func classify(_ node: FileNode) -> Classification? {
        classify(node, path: node.path, parentPath: node.parent?.path)
    }

    func classify(_ node: FileNode, path: String, parentPath: String?) -> Classification? {
        if node.isVirtual { return node.classification }
        let name = node.name
        let rel = relative(path)

        // Hard floor: never offered, whatever a rule says.
        if HardFloor.isProtected(path: path, rel: rel, name: name) {
            return Classification(kind: .protected, cost: .loss,
                                  explanation: "System or personal data store. Diskwise never offers this for cleanup.",
                                  action: .none, ruleID: "protected")
        }

        // Git worktrees: a `.git` *file* (not folder) pointing at the main repo. Safety-critical, so in code.
        if node.isDirectory && node.markers.contains(".git") {
            return Classification(kind: .gitWorktree, cost: .rebuild, owner: name,
                                  explanation: "Linked git worktree. Safe to remove only when it has no uncommitted changes; the branch stays in the main repo.",
                                  restore: "git worktree add <path> <branch>",
                                  action: .command(executable: "/usr/bin/git", arguments: ["worktree", "remove", path], workingDirectory: nil),
                                  ruleID: "git-worktree")
        }

        // A folder holding a protected location can't be claimed whole by any rule; look inside instead.
        if node.isDirectory && HardFloor.containsProtected(path: path, rel: rel) { return nil }

        let remote = rules.origin == .remote
        if remote && !HardFloor.remoteMayTouch(rel: rel) { return nil }

        for (i, rule) in rules.set.rules.enumerated() where matches(rule.match, i, node: node, path: path, parentPath: parentPath, rel: rel) {
            guard var c = classification(from: rule, node: node, rel: rel) else { continue }
            if remote, case .delete = c.action { c.action = .trash } // remote rules never delete outright
            if c.kind == .iosBackup { enrichBackup(&c, node: node) }
            return c
        }
        return nil
    }

    func matches(_ m: Rule.Match, _ i: Int, node: FileNode, path: String, parentPath: String?, rel: String) -> Bool {
        let wantsFiles = m.files ?? false
        if !(m.any ?? false) && node.isDirectory == wantsFiles { return false }
        if let names = m.names, !names.contains(node.name) { return false }
        if let suf = m.nameSuffixes, !suf.contains(where: { node.name.lowercased().hasSuffix($0) }) { return false }
        let e = expanded[i]
        if let p = e.path, path != p { return false }
        if let p = e.childOf, parentPath != p { return false }
        if let base = e.under, !path.hasPrefix(base + "/") { return false }
        if let base = e.notUnder, path == base || path.hasPrefix(base + "/") { return false }
        if let pm = m.parentMarkersAny, !(node.parent.map { p in pm.contains { p.markers.contains($0) } } ?? false) { return false }
        if let mm = m.markersAny, !mm.contains(where: { node.markers.contains($0) }) { return false }
        if let np = m.notParentNames, let pn = node.parent?.name, np.contains(pn) { return false }
        if let min = m.minBytes, node.size < min { return false }
        if let days = m.unusedDays {
            guard let used = node.lastUsed ?? node.modified else { return false }
            if now.timeIntervalSince(used) < Double(days) * 86_400 { return false }
        }
        return true
    }

    func classification(from rule: Rule, node: FileNode, rel: String) -> Classification? {
        guard let kind = ItemKind(rawValue: rule.kind), let cost = CostLabel(title: rule.cost) else { return nil }
        var owner = rule.owner
        switch owner {
        case "$parent": owner = node.parent?.name
        case "$name": owner = node.name
        case "$app":
            let parts = rel.split(separator: "/")
            owner = parts.count > 3 ? String(parts[3]) : nil
        default: break
        }
        var restore = rule.restore
        if let pairs = rule.restoreByParentMarker, let markers = node.parent?.markers {
            for pair in pairs where pair.count == 2 && markers.contains(pair[0]) { restore = pair[1]; break }
        }
        let action: CleanAction
        switch rule.action.type {
        case "delete": action = .delete
        case "trash": action = .trash
        case "evict": action = .evict
        case "none": action = .none
        case "command":
            guard let cmd = rule.action.command, !cmd.isEmpty else { return nil }
            let args = cmd.map { $0 == "$path" ? node.path : $0 }
            let cwd: String? = switch rule.action.cwd {
            case "$parent": node.parent?.path
            case "$self": node.path
            default: nil
            }
            action = .command(executable: "/usr/bin/env", arguments: args, workingDirectory: cwd)
        default: return nil
        }
        return Classification(kind: kind, cost: cost, owner: owner, explanation: rule.explanation,
                              restore: restore, action: action, ruleID: rule.id, isContainer: rule.container ?? false)
    }

    /// Names an iOS backup after its device and date, read from the backup's Info.plist.
    func enrichBackup(_ c: inout Classification, node: FileNode) {
        let info = node.path + "/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: info) else { return }
        if let device = dict["Device Name"] as? String { c.owner = device }
        if let date = dict["Last Backup Date"] as? Date {
            let f = DateFormatter(); f.dateStyle = .medium
            c.explanation = "Local backup of \(c.owner ?? "a device") from \(f.string(from: date)). Gone for good unless the device or iCloud has another backup."
        }
    }
}
