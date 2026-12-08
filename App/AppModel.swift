import AppKit
import DiskwiseCore
import Observation
import SwiftUI

enum ViewMode: String, CaseIterable, Identifiable {
    case treemap = "Treemap"
    case ranked = "Largest"
    case byCost = "By Cost"
    case tree = "Folders"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .treemap: "square.grid.3x3.square"
        case .ranked: "list.number"
        case .byCost: "dollarsign.circle"
        case .tree: "list.bullet.indent"
        }
    }
}

enum ScanState: Equatable {
    case idle
    case scanning(files: Int, bytes: Int64, path: String)
    case done
    case failed(String)
}

@Observable
@MainActor
final class AppModel {
    var scanRoot: String = NSHomeDirectory()
    var state: ScanState = .idle
    var result: ScanResult?
    var candidates: [FileNode] = []
    var volume: VolumeSummary?

    /// The folder the treemap and tree are showing (drill-down target).
    var current: FileNode?
    /// The item the inspector describes.
    var focused: FileNode?
    /// Ticked items, shared by every view.
    var selection: Set<FileNode.ID> = []
    var mode: ViewMode = .treemap
    var showInspector = true
    var showReview = false
    var hasFullDiskAccess = FullDiskAccess.isGranted

    private var nodesByID: [Int: FileNode] = [:]
    private var scanTask: Task<Void, Never>?
    /// When the shown scan was loaded from the saved index instead of scanned this session.
    var loadedFromIndex: Date?
    private let index = try? ScanIndex()

    var root: FileNode? { result?.root }

    init() {
        // `open Diskwise.app --args -scanPath ~/code -viewMode Largest` scans on launch.
        let d = UserDefaults.standard
        if let p = d.string(forKey: "scanPath") {
            scanRoot = (p as NSString).expandingTildeInPath
            if let m = d.string(forKey: "viewMode").flatMap(ViewMode.init(rawValue:)) { mode = m }
            Task { @MainActor in self.scan() }
        } else {
            loadLastScan()
        }
    }

    var selectedNodes: [FileNode] {
        selection.compactMap { nodesByID[$0] }.sorted { $0.size > $1.size }
    }

    var selectedBytes: Int64 {
        // Don't double count a child picked together with its ancestor.
        let nodes = selectedNodes
        let ids = Set(nodes.map(\.id))
        return nodes.filter { n in !n.ancestors.contains { ids.contains($0.id) } }.reduce(0) { $0 + $1.size }
    }

    var worstSelectedCost: CostLabel? {
        selectedNodes.compactMap { $0.effectiveClassification?.cost }.max()
    }

    func node(_ id: FileNode.ID) -> FileNode? { nodesByID[id] }

    // MARK: Scanning

    func chooseFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: scanRoot)
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url {
            scanRoot = url.path
            scan()
        }
    }

    func scan() {
        scanTask?.cancel()
        hasFullDiskAccess = FullDiskAccess.isGranted
        let rootPath = scanRoot
        state = .scanning(files: 0, bytes: 0, path: rootPath)
        selection = []
        focused = nil
        let index = index
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let scanner = Scanner()
                scanner.excluded = Exclusions.paths
                let r = try scanner.scan(root: rootPath, progress: { p in
                    Task { @MainActor in
                        guard let self, case .scanning = self.state else { return }
                        self.state = .scanning(files: p.filesSeen, bytes: p.bytesSeen, path: p.currentPath)
                    }
                }, isCancelled: { Task.isCancelled })
                _ = try? index?.save(r)
                let prepared = AppModel.prepare(r)
                await MainActor.run {
                    guard let self else { return }
                    self.apply(r, prepared)
                    self.loadedFromIndex = nil
                }
                await Stats.send([Stats.scanEvent(r)], appVersion: AppInfo.version, endpoint: AppInfo.statsURL)
            } catch is CancellationError {
                await MainActor.run { self?.state = .idle }
            } catch {
                await MainActor.run { self?.state = .failed(error.localizedDescription) }
            }
        }
    }

    func cancelScan() { scanTask?.cancel() }

    struct Prepared: @unchecked Sendable { let candidates: [FileNode]; let byID: [Int: FileNode] }

    /// Classifies, splits Docker by type, and indexes nodes. Runs off the main thread.
    nonisolated static func prepare(_ r: ScanResult) -> Prepared {
        let classifier = Classifier(rules: LoadedRules.current())
        classifier.classifyTree(r.root)
        DockerInspector.enrich(r.root, usage: DockerInspector.usage())
        var byID: [Int: FileNode] = [:]
        var next = (r.root.children.isEmpty ? 0 : 0)
        r.root.walk { n in
            if n.isVirtual { next -= 1; n.reassignID(next) } // virtual items get unique negative ids
            byID[n.id] = n
            return true
        }
        return Prepared(candidates: classifier.candidates(in: r.root), byID: byID)
    }

    private func apply(_ r: ScanResult, _ p: Prepared) {
        result = r
        candidates = p.candidates
        nodesByID = p.byID
        current = r.root
        volume = VolumeSummary.forPath(r.root.name)
        scanRoot = r.root.name
        state = .done
    }

    /// Shows the last saved scan, dated and read-only, without touching the disk. Never scans.
    func loadLastScan() {
        guard result == nil, let index, let saved = index.latest else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let r = index.load(saved) else { return }
            let prepared = AppModel.prepare(r)
            await MainActor.run {
                guard let self, self.result == nil else { return }
                self.apply(r, prepared)
                self.loadedFromIndex = saved.finishedAt
            }
        }
    }

    // MARK: Navigation and selection

    func drill(into node: FileNode) {
        guard node.isDirectory, !node.children.isEmpty else { return }
        current = node
        focused = node
    }

    func toggle(_ node: FileNode) {
        if selection.contains(node.id) { selection.remove(node.id) } else { selection.insert(node.id) }
    }

    /// Rule-based pick: every candidate with this cost or cheaper, skipping recently used items.
    func pick(maxCost: CostLabel, recentDays: Int = 7) {
        let cutoff = Date().addingTimeInterval(-Double(recentDays) * 86_400)
        for n in candidates {
            guard let c = n.classification, c.cost <= maxCost, c.action != .none, c.kind != .protected,
                  c.kind != .gitWorktree else { continue }
            if let m = n.modified, m > cutoff { continue }
            selection.insert(n.id)
        }
    }

    func pick(kind: ItemKind, olderThanDays: Int) {
        let cutoff = Date().addingTimeInterval(-Double(olderThanDays) * 86_400)
        for n in candidates where n.classification?.kind == kind && (n.modified ?? .distantPast) < cutoff {
            selection.insert(n.id)
        }
    }

    func select(paths: [String]) {
        let wanted = Set(paths)
        for (id, n) in nodesByID where wanted.contains(n.path) { selection.insert(id) }
    }

    /// Adds the item to the exclusion list and hides it now; the next scan skips it entirely.
    func neverShow(_ node: FileNode) {
        guard !node.isVirtual else { return }
        Exclusions.add(node.path)
        let p = node.path
        for (id, n) in nodesByID where n.path == p || n.path.hasPrefix(p + "/") {
            selection.remove(id)
        }
        node.parent?.children.removeAll { $0.id == node.id }
        candidates.removeAll { $0.path == p || $0.path.hasPrefix(p + "/") }
        if focused?.id == node.id { focused = nil }
    }

    func reveal(_ node: FileNode) {
        NSWorkspace.shared.activateFileViewerSelecting([node.url])
    }

    // MARK: After cleanup

    /// Removes cleaned items from the tree and subtracts their size from ancestors,
    /// so the views update without a full rescan.
    func applyCleanup(removedPaths: Set<String>) {
        for (id, n) in nodesByID where removedPaths.contains(n.path) {
            for a in n.ancestors {
                a.size -= n.size
                a.fileCount -= n.fileCount
            }
            n.parent?.children.removeAll { $0.id == n.id }
            selection.remove(id)
            n.walk { nodesByID[$0.id] = nil; return true }
        }
        candidates.removeAll { removedPaths.contains($0.path) }
        if let f = focused, removedPaths.contains(f.path) { focused = nil }
        volume = VolumeSummary.forPath(scanRoot)
    }
}

enum FullDiskAccess {
    /// TCC.db is only readable with Full Disk Access.
    static var isGranted: Bool {
        FileManager.default.isReadableFile(atPath: "/Library/Application Support/com.apple.TCC/TCC.db")
            || FileManager.default.isReadableFile(atPath: NSHomeDirectory() + "/Library/Safari/Bookmarks.plist")
    }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

extension CostLabel {
    var color: Color {
        switch self {
        case .free: Color(red: 0.20, green: 0.62, blue: 0.40)
        case .rebuild: Color(red: 0.22, green: 0.47, blue: 0.80)
        case .redownload: Color(red: 0.55, green: 0.38, blue: 0.80)
        case .loss: Color(red: 0.80, green: 0.33, blue: 0.27)
        }
    }
}

extension FileNode {
    var tint: Color {
        if let c = effectiveClassification {
            return c.kind == .protected ? Color.gray.opacity(0.6) : c.cost.color
        }
        return isDirectory ? Color(white: 0.55) : Color(white: 0.65)
    }

    var optionalChildren: [FileNode]? {
        isDirectory && !children.isEmpty ? children : nil
    }

    var displayName: String {
        if isVirtual { return classification?.owner ?? name }
        return parent == nil ? (name as NSString).abbreviatingWithTildeInPath : name
    }
}
