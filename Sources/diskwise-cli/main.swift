import Foundation
import DiskwiseCore

let usage = """
usage: diskwise scan [PATH] [--top N] [--json] [--save]   scan and list cleanup candidates (default PATH: ~)
       diskwise review PATH... [--json]          run safety checks on items
       diskwise clean PATH... [--yes]            dry run unless --yes is given
       diskwise history [--json]                 show the cleanup log
"""

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func flag(_ name: String) -> Bool {
    if let i = args.firstIndex(of: name) { args.remove(at: i); return true }
    return false
}
@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...i + 1); return v
}
func pad(_ s: String, _ n: Int) -> String { s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count) }
func lpad(_ s: String, _ n: Int) -> String { s.count >= n ? s : String(repeating: " ", count: n - s.count) + s }
func tilde(_ p: String) -> String { p.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

let json = flag("--json")
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
encoder.dateEncodingStrategy = .iso8601

/// Synthetic parents must outlive the nodes that point at them (parent links are weak).
var retainedParents: [FileNode] = []

@MainActor func nodeFor(path: String) throws -> FileNode {
    let scanner = Scanner()
    scanner.keepFilesLargerThan = 1
    let r = try scanner.scan(root: path)
    // Re-root the node so the classifier sees its real parent context.
    let parentPath = (path as NSString).deletingLastPathComponent
    let parent = FileNode(id: -1, name: parentPath, isDirectory: true, parent: nil)
    retainedParents.append(parent)
    let fs = FileManager.default
    for m in Scanner.markerNames where fs.fileExists(atPath: parentPath + "/" + m) { parent.markers.insert(m) }
    let node = FileNode(id: r.root.id, name: (path as NSString).lastPathComponent, isDirectory: r.root.isDirectory, parent: parent)
    node.children = r.root.children
    for c in node.children { c.parent = node }
    node.size = r.root.size; node.sharedBytes = r.root.sharedBytes; node.fileCount = r.root.fileCount
    node.modified = r.root.modified; node.markers = r.root.markers; node.hiddenBytes = r.root.hiddenBytes
    node.classification = Classifier(rules: LoadedRules.current()).classify(node)
    return node
}

guard let command = args.first else { print(usage); exit(64) }
args.removeFirst()

switch command {
case "scan":
    let top = Int(option("--top") ?? "25") ?? 25
    let save = flag("--save")
    let root = args.first.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
    FileHandle.standardError.write("Scanning \(tilde(root))…\n".data(using: .utf8)!)
    let scanner = Scanner()
    scanner.excluded = Exclusions.paths
    if let w = ProcessInfo.processInfo.environment["DISKWISE_WORKERS"].flatMap(Int.init) { scanner.workers = w }
    let result = try scanner.scan(root: root, progress: { p in
        FileHandle.standardError.write("\r\(p.filesSeen) files, \(p.bytesSeen.byteString)      ".data(using: .utf8)!)
    })
    FileHandle.standardError.write("\r".data(using: .utf8)!)
    let classifier = Classifier(rules: LoadedRules.current())
    classifier.classifyTree(result.root)
    DockerInspector.enrich(result.root, usage: DockerInspector.usage())
    let cands = classifier.candidates(in: result.root)
    if save { try? ScanIndex().save(result) }
    if json {
        struct Row: Encodable { let path: String; let size: Int64; let shared: Int64; let kind: String; let cost: String; let owner: String?; let restore: String?; let action: String; let modified: Date? }
        let rows = cands.prefix(top).map { n in
            Row(path: n.path, size: n.size, shared: n.sharedBytes, kind: n.classification!.kind.rawValue,
                cost: n.classification!.cost.title, owner: n.classification!.owner, restore: n.classification!.restore,
                action: n.classification!.action.summary, modified: n.modified)
        }
        print(String(decoding: try encoder.encode(rows), as: UTF8.self))
    } else {
        print("Scanned \(tilde(root)): \(result.root.size.byteString) in \(result.filesSeen) files, \(String(format: "%.1f", result.duration)) s. Hidden: \(result.root.hiddenBytes.byteString). Unreadable: \(result.unreadable.count).")
        if let v = VolumeSummary.forPath(root) {
            print("Volume: \(v.used.byteString) used of \(v.total.byteString), \(v.purgeable.byteString) purgeable.")
        }
        print("")
        print(pad("SIZE", 10), pad("COST", 12), pad("KIND", 16), "PATH")
        var byCost: [CostLabel: Int64] = [:]
        // Count each byte once: skip items nested inside another candidate.
        for n in cands where n.classification?.kind != .protected && !n.ancestors.contains(where: { $0.classification != nil }) {
            byCost[n.classification!.cost, default: 0] += n.size
        }
        for n in cands.prefix(top) {
            let c = n.classification!
            let label = n.isVirtual ? tilde(n.parent?.path ?? "") + " › " + (c.owner ?? n.name) : tilde(n.path)
            print(lpad(n.size.byteString, 10), pad(c.cost.title, 12), pad(c.kind.rawValue, 16), label)
        }
        print("")
        print("By cost: " + CostLabel.allCases.map { "\($0.title) \((byCost[$0] ?? 0).byteString)" }.joined(separator: " · "))
    }

case "review", "clean":
    guard !args.contains(where: { $0.hasPrefix("-") && $0 != "--yes" }), !args.isEmpty else { print(usage); exit(64) }
    let yes = flag("--yes")
    let checker = SafetyChecker()
    let reviews = try args.map { try checker.review(nodeFor(path: ($0 as NSString).expandingTildeInPath)) }
    if json && command == "review" {
        print(String(decoding: try encoder.encode(reviews), as: UTF8.self)); exit(0)
    }
    for r in reviews {
        print("\(tilde(r.path))  \(r.size.byteString), frees ~\(r.reclaimable.byteString)  [\(r.effectiveCost.title)] \(r.classification.kind.rawValue)")
        print("  \(r.classification.explanation)")
        if let restore = r.classification.restore { print("  Restore: \(restore)") }
        print("  Action: \(r.classification.action.summary)")
        for c in r.checks { print("  \(["✓", "i", "!", "✗"][c.severity.rawValue]) \(c.check): \(c.detail)") }
    }
    if command == "clean" {
        let cleaner = Cleaner()
        let plan = cleaner.plan(reviews)
        let blocked = reviews.filter(\.isBlocked).count
        if blocked > 0 { print("\n\(blocked) item(s) blocked by safety checks and left out.") }
        if !yes { print("\nDry run. Re-run with --yes to perform:") }
        let records = cleaner.execute(plan, reviews: reviews, dryRun: !yes)
        for r in records {
            print("  \(r.succeeded ? "✓" : "✗") \(r.action)  \(tilde(r.path))  \(r.bytesFreed.byteString)\(r.message.map { "  (\($0))" } ?? "")")
        }
    }

case "history":
    let h = Cleaner().history()
    if json { print(String(decoding: try encoder.encode(h), as: UTF8.self)) }
    else {
        let df = DateFormatter(); df.dateStyle = .short; df.timeStyle = .short
        for r in h { print(df.string(from: r.date), r.dryRun ? "dry" : "   ", r.succeeded ? "✓" : "✗", lpad(r.bytesFreed.byteString, 10), r.action, tilde(r.path)) }
    }

default:
    print(usage); exit(64)
}
