import Darwin
import Foundation

public struct ScanProgress: Sendable {
    public var filesSeen: Int
    public var bytesSeen: Int64
    public var currentPath: String
}

public struct ScanResult: @unchecked Sendable {
    public let root: FileNode
    public let filesSeen: Int
    public let unreadable: [String]
    public let duration: TimeInterval
    public let finishedAt: Date
}

/// Walks a folder once with fts(3), counting allocated blocks (st_blocks * 512) so sparse
/// and compressed files are honest, and counting a hardlinked inode only the first time
/// it is seen, so pnpm stores and similar don't inflate totals.
///
/// APFS clones share blocks too but expose no link count; their sizes are still counted per copy.
public final class Scanner: @unchecked Sendable {
    /// Files at least this big get their own node (so they show in the treemap); smaller ones roll up.
    public var keepFilesLargerThan: Int64 = 50 * 1_000_000

    /// File names worth remembering on their parent folder, used by the classifier.
    public static let markerNames: Set<String> = [
        ".git", "Cargo.toml", "package.json", "pnpm-lock.yaml", "yarn.lock", "package-lock.json",
        "pyvenv.cfg", "pyproject.toml", "requirements.txt", "uv.lock", "go.mod", "build.gradle",
        "build.gradle.kts", "Package.swift", "Podfile", "next.config.js", "next.config.mjs",
        "next.config.ts", "CACHEDIR.TAG", "Info.plist",
    ]

    private struct InodeKey: Hashable { let dev: Int32; let ino: UInt64 }

    public init() {}

    public func scan(
        root rootPath: String,
        progress: (@Sendable (ScanProgress) -> Void)? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> ScanResult {
        let start = Date()
        let standardized = (rootPath as NSString).standardizingPath

        var nextID = 0
        var seenInodes = Set<InodeKey>()
        var unreadable: [String] = []
        var filesSeen = 0
        var bytesSeen: Int64 = 0
        var stack: [FileNode] = []
        var root: FileNode?
        var lastReport = Date.distantPast

        guard let cPath = strdup(standardized) else { throw CocoaError(.fileReadUnknown) }
        defer { free(cPath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        // FTS_XDEV: stay on one volume. FTS_PHYSICAL: never follow symlinks.
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: standardized])
        }
        defer { fts_close(fts) }

        func entryName(_ ent: UnsafeMutablePointer<FTSENT>) -> String {
            withUnsafePointer(to: &ent.pointee.fts_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
        }

        func mtime(_ st: stat) -> Date {
            Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        }

        func popDirectory() {
            let dir = stack.removeLast()
            guard let parent = stack.last else { return }
            parent.size += dir.size
            parent.sharedBytes += dir.sharedBytes
            parent.fileCount += dir.fileCount
            parent.hiddenBytes += dir.isHidden ? dir.size : dir.hiddenBytes
            if let m = dir.modified, m > (parent.modified ?? .distantPast) { parent.modified = m }
        }

        while let ent = fts_read(fts) {
            if filesSeen & 0x3FF == 0, isCancelled() { throw CancellationError() }
            let info = Int32(ent.pointee.fts_info)
            let level = Int(ent.pointee.fts_level)

            switch info {
            case FTS_D:
                // Keep the stack aligned with fts depth even if a post-order visit went missing.
                while stack.count > level { popDirectory() }
                nextID += 1
                let name = level == 0 ? standardized : entryName(ent)
                let node = FileNode(id: nextID, name: name, isDirectory: true, parent: stack.last)
                if let st = ent.pointee.fts_statp?.pointee {
                    node.size = Int64(st.st_blocks) * 512
                    node.modified = mtime(st)
                }
                stack.last?.children.append(node)
                if root == nil { root = node }
                stack.append(node)

            case FTS_DNR:
                // fts returns the directory again with FTS_DNR (instead of FTS_DP) when it can't list it.
                unreadable.append(String(cString: ent.pointee.fts_path))
                if stack.count == level + 1 { popDirectory() }

            case FTS_DP:
                while stack.count > level + 1 { popDirectory() }
                if stack.count == level + 1 { popDirectory() }

            case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                guard let dir = stack.last, let st = ent.pointee.fts_statp?.pointee else { continue }
                let name = entryName(ent)
                var allocated = Int64(st.st_blocks) * 512
                if st.st_nlink > 1 && info == FTS_F {
                    let key = InodeKey(dev: st.st_dev, ino: st.st_ino)
                    if seenInodes.insert(key).inserted {
                        dir.sharedBytes += allocated
                    } else {
                        allocated = 0
                    }
                }
                filesSeen += 1
                bytesSeen += allocated
                dir.size += allocated
                dir.fileCount += 1
                if name.hasPrefix(".") { dir.hiddenBytes += allocated }
                let m = mtime(st)
                if m > (dir.modified ?? .distantPast) { dir.modified = m }
                if Scanner.markerNames.contains(name) { dir.markers.insert(name) }
                if allocated >= keepFilesLargerThan {
                    nextID += 1
                    let f = FileNode(id: nextID, name: name, isDirectory: false, parent: dir)
                    f.size = allocated
                    f.fileCount = 1
                    f.modified = m
                    dir.children.append(f)
                }
                if let progress, filesSeen & 0xFFF == 0 {
                    let now = Date()
                    if now.timeIntervalSince(lastReport) > 0.1 {
                        lastReport = now
                        progress(ScanProgress(filesSeen: filesSeen, bytesSeen: bytesSeen,
                                              currentPath: String(cString: ent.pointee.fts_path)))
                    }
                }

            case FTS_ERR, FTS_NS:
                unreadable.append(String(cString: ent.pointee.fts_path))

            default:
                break
            }
        }

        // A .git *directory* marker is recorded via FTS_D, not as a file; fold those in.
        guard let root else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: standardized]) }
        root.walk { node in
            guard node.isDirectory else { return false }
            for c in node.children where c.isDirectory && Scanner.markerNames.contains(c.name) {
                node.markers.insert(c.name + "/")
            }
            return true
        }
        root.sortChildrenBySize()

        return ScanResult(root: root, filesSeen: filesSeen, unreadable: unreadable,
                          duration: Date().timeIntervalSince(start), finishedAt: Date())
    }
}
