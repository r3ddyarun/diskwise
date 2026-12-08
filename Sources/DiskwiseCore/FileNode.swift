import Foundation

/// What a folder is, as far as the classifier can tell.
public enum ItemKind: String, Codable, Sendable, CaseIterable {
    case buildOutput = "Build output"
    case packageCache = "Package cache"
    case gitWorktree = "Git worktree"
    case gitRepo = "Git repo"
    case docker = "Docker data"
    case xcode = "Xcode"
    case appCache = "App cache"
    case appData = "App data"
    case cloudSync = "Cloud-synced"
    case toolchain = "Toolchain"
    case aiModels = "AI models"
    case logs = "Logs"
    case trash = "Trash"
    case media = "Personal media"
    case installer = "Installer"
    case oldDownload = "Old download"
    case iosBackup = "iOS backup"
    case largeOldFile = "Large old file"
    case protected = "Protected"
    case unknown = "Untagged"
}

/// What it costs to delete an item. Ordered from cheapest to most expensive.
public enum CostLabel: Int, Codable, Sendable, Comparable, CaseIterable {
    case free = 0
    case rebuild = 1
    case redownload = 2
    case loss = 3

    public static func < (a: CostLabel, b: CostLabel) -> Bool { a.rawValue < b.rawValue }

    public var title: String {
        switch self {
        case .free: "Free"
        case .rebuild: "Rebuild"
        case .redownload: "Re-download"
        case .loss: "Loss"
        }
    }

    public init?(title: String) {
        guard let c = CostLabel.allCases.first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) else { return nil }
        self = c
    }

    public var meaning: String {
        switch self {
        case .free: "Regenerates by itself, no effort"
        case .rebuild: "Comes back after a command or a slow first run"
        case .redownload: "Comes back from the network"
        case .loss: "Can't be recovered from anywhere else"
        }
    }
}

/// How an item is removed.
public enum CleanAction: Codable, Sendable, Equatable {
    /// Move to the Trash (default for anything not Free/Rebuild).
    case trash
    /// Delete outright (Free and Rebuild items).
    case delete
    /// Run a tool-native command instead of touching files directly.
    case command(executable: String, arguments: [String], workingDirectory: String?)
    /// Remove the local copy of cloud-synced files; they download again on open.
    case evict
    /// Shown for information only; the app does not remove it.
    case none

    public var summary: String {
        switch self {
        case .trash: "Move to Trash"
        case .delete: "Delete"
        case let .command(exe, args, _): ([URL(fileURLWithPath: exe).lastPathComponent] + args).joined(separator: " ")
        case .evict: "Make online-only"
        case .none: "No action"
        }
    }
}

/// The classifier's verdict for one folder.
public struct Classification: Codable, Sendable, Equatable {
    public var kind: ItemKind
    public var cost: CostLabel
    public var owner: String?
    public var explanation: String
    public var restore: String?
    public var action: CleanAction
    /// Id of the rule that produced this, for logs and opt-in stats.
    public var ruleID: String
    /// Also look for cheaper items inside (app data folders, Docker's disk image).
    public var isContainer: Bool

    public init(kind: ItemKind, cost: CostLabel, owner: String? = nil, explanation: String,
                restore: String? = nil, action: CleanAction, ruleID: String = "builtin", isContainer: Bool = false) {
        self.kind = kind
        self.cost = cost
        self.owner = owner
        self.explanation = explanation
        self.restore = restore
        self.action = action
        self.ruleID = ruleID
        self.isContainer = isContainer
    }
}

/// One node in the scan tree. Directories always get a node; files only when they are
/// larger than the scanner's `keepFilesLargerThan` threshold, the rest roll up into
/// their folder's totals to keep memory bounded on million-file disks.
public final class FileNode: Identifiable, Hashable, @unchecked Sendable {
    public internal(set) var id: Int
    public let name: String
    public let isDirectory: Bool
    public weak var parent: FileNode?
    public var children: [FileNode] = []

    /// Allocated bytes on disk, hardlinked files counted once per scan.
    public var size: Int64 = 0
    /// Bytes in files whose link count is above one; deleting this folder frees at most `size - sharedBytes`.
    public var sharedBytes: Int64 = 0
    /// Bytes inside dot-folders and dot-files below this node.
    public var hiddenBytes: Int64 = 0
    public var fileCount: Int = 0
    public var modified: Date?
    /// Interesting file names seen directly inside this folder (Cargo.toml, .git, pyvenv.cfg ...).
    public var markers: Set<String> = []
    public var classification: Classification?
    /// Spotlight's "last opened" date, filled in for large files only.
    public var lastUsed: Date?
    /// Not a real file: a synthetic item such as "Docker build cache".
    public var isVirtual = false

    public func reassignID(_ new: Int) { id = new }

    public init(id: Int, name: String, isDirectory: Bool, parent: FileNode?) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.parent = parent
    }

    public var isHidden: Bool { name.hasPrefix(".") }

    /// Full path, rebuilt from the parent chain (the root node stores its absolute path as its name).
    public var path: String {
        guard let parent else { return name }
        let base = parent.path
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    public var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }

    /// The nearest classification on this node or an ancestor.
    public var effectiveClassification: Classification? {
        var n: FileNode? = self
        while let cur = n {
            if let c = cur.classification { return c }
            n = cur.parent
        }
        return nil
    }

    public var ancestors: [FileNode] {
        var out: [FileNode] = []
        var n = parent
        while let cur = n { out.append(cur); n = cur.parent }
        return out.reversed()
    }

    public func sortChildrenBySize() {
        children.sort { $0.size > $1.size }
        for c in children where c.isDirectory { c.sortChildrenBySize() }
    }

    /// Depth-first walk; return false from `visit` to skip a subtree.
    public func walk(_ visit: (FileNode) -> Bool) {
        guard visit(self) else { return }
        for c in children { c.walk(visit) }
    }

    public static func == (a: FileNode, b: FileNode) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public extension Int64 {
    /// "12.4 GB" style, decimal units like Finder.
    var byteString: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}
