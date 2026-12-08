import CoreServices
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

/// Walks a folder with one worker per CPU core, reading each directory in bulk with
/// getattrlistbulk(2). Sizes are allocated blocks (honest for sparse and compressed files);
/// a hardlinked inode is counted only the first time it is seen, so pnpm stores and similar
/// don't inflate totals. Stays on one volume. Excluded paths are skipped entirely.
///
/// APFS clones share blocks too but expose no link count; the review sheet measures their
/// private size separately before anything is removed.
public final class Scanner: @unchecked Sendable {
    /// Files at least this big get their own node (so they show in the treemap); smaller ones roll up.
    public var keepFilesLargerThan: Int64 = 50 * 1_000_000
    /// Folders whose files all get their own node (old-downloads rule needs them).
    public var keepAllFilesIn: Set<String> = [NSHomeDirectory() + "/Downloads"]
    /// Absolute paths never scanned or offered.
    public var excluded: Set<String> = []
    /// Large files get Spotlight's last-opened date (for the large-old-files rule).
    public var lookUpLastUsedFrom: Int64 = 1_000_000_000
    public var workers = max(2, ProcessInfo.processInfo.activeProcessorCount)

    /// File names worth remembering on their parent folder, used by the classifier.
    public static let markerNames: Set<String> = [
        ".git", "Cargo.toml", "package.json", "pnpm-lock.yaml", "yarn.lock", "package-lock.json", "bun.lockb",
        "pyvenv.cfg", "pyproject.toml", "requirements.txt", "uv.lock", "poetry.lock", "go.mod", "build.gradle",
        "build.gradle.kts", "Package.swift", "Podfile", "next.config.js", "next.config.mjs",
        "next.config.ts", "CACHEDIR.TAG", "Info.plist",
    ]

    public init() {}

    // MARK: Shared state

    private final class State: @unchecked Sendable {
        let lock = NSCondition()
        var queue: [FileNode] = []
        var active = 0
        var cancelled = false
        var filesSeen = 0
        var bytesSeen: Int64 = 0
        var unreadable: [String] = []
        var lastPath = ""
        // Hardlink dedupe: inode → seen, sharded to keep lock contention low.
        let inodeLocks = (0..<32).map { _ in NSLock() }
        var inodeShards = [Set<UInt64>](repeating: [], count: 32)

        func firstSighting(_ ino: UInt64) -> Bool {
            let i = Int(ino % 32)
            inodeLocks[i].lock(); defer { inodeLocks[i].unlock() }
            return inodeShards[i].insert(ino).inserted
        }
    }

    public func scan(
        root rootPath: String,
        progress: (@Sendable (ScanProgress) -> Void)? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) throws -> ScanResult {
        let start = Date()
        let standardized = (rootPath as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: standardized])
        }
        var st = stat()
        guard lstat(standardized, &st) == 0 else { throw CocoaError(.fileReadNoPermission) }
        let rootDev = st.st_dev

        let root = FileNode(id: 0, name: standardized, isDirectory: true, parent: nil)
        root.modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        let state = State()
        state.queue = [root]

        let group = DispatchGroup()
        for _ in 0..<workers {
            group.enter()
            Thread.detachNewThread { [self] in
                var buffer = [UInt8](repeating: 0, count: 256 * 1024)
                while let dir = next(state, isCancelled) {
                    let children = list(dir, rootDev: rootDev, state: state, buffer: &buffer)
                    finish(state, push: children)
                }
                group.leave()
            }
        }

        // Report progress from the calling thread while workers run.
        while group.wait(timeout: .now() + .milliseconds(150)) == .timedOut {
            if isCancelled() {
                state.lock.lock(); state.cancelled = true; state.lock.broadcast(); state.lock.unlock()
            }
            if let progress {
                state.lock.lock()
                let p = ScanProgress(filesSeen: state.filesSeen, bytesSeen: state.bytesSeen, currentPath: state.lastPath)
                state.lock.unlock()
                progress(p)
            }
        }
        if state.cancelled { throw CancellationError() }

        // Single-threaded post-order pass: roll sizes up, assign ids, record folder markers.
        var nextID = 0
        func rollUp(_ n: FileNode) {
            nextID += 1
            n.id = nextID
            for c in n.children {
                rollUp(c)
                guard c.isDirectory else { continue }
                n.size += c.size
                n.sharedBytes += c.sharedBytes
                n.fileCount += c.fileCount
                n.hiddenBytes += c.isHidden ? c.size : c.hiddenBytes
                if let m = c.modified, m > (n.modified ?? .distantPast) { n.modified = m }
                if Scanner.markerNames.contains(c.name) { n.markers.insert(c.name + "/") }
            }
        }
        rollUp(root)
        root.sortChildrenBySize()

        return ScanResult(root: root, filesSeen: state.filesSeen, unreadable: state.unreadable,
                          duration: Date().timeIntervalSince(start), finishedAt: Date())
    }

    private func next(_ s: State, _ isCancelled: () -> Bool) -> FileNode? {
        s.lock.lock(); defer { s.lock.unlock() }
        while s.queue.isEmpty && s.active > 0 && !s.cancelled { s.lock.wait() }
        guard !s.cancelled, let d = s.queue.popLast() else { s.lock.broadcast(); return nil }
        s.active += 1
        return d
    }

    private func finish(_ s: State, push: [FileNode]) {
        s.lock.lock()
        s.queue.append(contentsOf: push)
        s.active -= 1
        s.lock.broadcast()
        s.lock.unlock()
    }

    // MARK: Reading one directory

    // Entry layout: 0 length u32 | 4 returned attribute_set_t (common, vol, dir, file, fork) | 24 name attrreference
    // 32 objtype u32 | 36 modtime timespec | 52 fileid u64 | 60 dir attrs (directories) or file attrs (files)
    private static let common: attrgroup_t = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
        | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FILEID)

    /// Lists `dir`, adds file sizes to it, and returns its subdirectories (already attached as children).
    private func list(_ dir: FileNode, rootDev: dev_t, state: State, buffer: inout [UInt8]) -> [FileNode] {
        let dirPath = dir.path
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            state.lock.lock(); state.unreadable.append(dirPath); state.lock.unlock()
            return []
        }
        defer { close(fd) }

        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr = Self.common
        al.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        al.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        var subdirs: [FileNode] = []
        var files = 0
        var bytes: Int64 = 0
        let keepAll = keepAllFilesIn.contains(dirPath)

        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                getattrlistbulk(fd, &al, raw.baseAddress, raw.count, UInt64(FSOPT_PACK_INVAL_ATTRS | FSOPT_NOFOLLOW))
            }
            if count <= 0 {
                if count < 0 { state.lock.lock(); state.unreadable.append(dirPath); state.lock.unlock() }
                break
            }
            buffer.withUnsafeBytes { raw in
                var off = 0
                for _ in 0..<count {
                    let entry = off
                    let length = Int(raw.loadUnaligned(fromByteOffset: entry, as: UInt32.self))
                    off += length
                    let nameRef = entry + 24
                    let nameOff = Int(raw.loadUnaligned(fromByteOffset: nameRef, as: Int32.self))
                    let nameLen = Int(raw.loadUnaligned(fromByteOffset: nameRef + 4, as: UInt32.self))
                    let nameStart = nameRef + nameOff
                    // attrreference length includes the trailing NUL.
                    let name = String(decoding: UnsafeRawBufferPointer(rebasing: raw[nameStart..<(nameStart + max(0, nameLen - 1))]), as: UTF8.self)
                    let type = raw.loadUnaligned(fromByteOffset: entry + 32, as: UInt32.self)
                    let mtime = raw.loadUnaligned(fromByteOffset: entry + 36, as: Int.self)
                    let fileID = raw.loadUnaligned(fromByteOffset: entry + 52, as: UInt64.self)
                    // Dir- and file-only attributes are packed only when they apply, so walk the
                    // returned bitmap instead of fixed offsets.
                    let retDir = raw.loadUnaligned(fromByteOffset: entry + 12, as: UInt32.self)
                    let retFile = raw.loadUnaligned(fromByteOffset: entry + 16, as: UInt32.self)
                    var p = entry + 60
                    var mountStatus: UInt32 = 0
                    if retDir & UInt32(ATTR_DIR_MOUNTSTATUS) != 0 {
                        mountStatus = raw.loadUnaligned(fromByteOffset: p, as: UInt32.self); p += 4
                    }
                    var links: UInt32 = 1
                    if retFile & UInt32(ATTR_FILE_LINKCOUNT) != 0 {
                        links = raw.loadUnaligned(fromByteOffset: p, as: UInt32.self); p += 4
                    }
                    var alloc: Int64 = 0
                    if retFile & UInt32(ATTR_FILE_ALLOCSIZE) != 0 {
                        alloc = raw.loadUnaligned(fromByteOffset: p, as: Int64.self); p += 8
                    }
                    let modified = Date(timeIntervalSince1970: TimeInterval(mtime))

                    if type == UInt32(VDIR.rawValue) {
                        let childPath = dirPath + "/" + name
                        if mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0 || excluded.contains(childPath) { continue }
                        let child = FileNode(id: 0, name: name, isDirectory: true, parent: dir)
                        child.modified = modified
                        dir.children.append(child)
                        subdirs.append(child)
                        continue
                    }
                    // Regular files, symlinks and others: count allocated blocks.
                    if links > 1 && type == UInt32(VREG.rawValue) {
                        if state.firstSighting(fileID) { dir.sharedBytes += alloc } else { alloc = 0 }
                    }
                    files += 1
                    bytes += alloc
                    dir.size += alloc
                    dir.fileCount += 1
                    if name.hasPrefix(".") { dir.hiddenBytes += alloc }
                    if modified > (dir.modified ?? .distantPast) { dir.modified = modified }
                    if Scanner.markerNames.contains(name) { dir.markers.insert(name) }
                    if alloc >= keepFilesLargerThan || (keepAll && alloc > 0) {
                        if excluded.contains(dirPath + "/" + name) { continue }
                        let f = FileNode(id: 0, name: name, isDirectory: false, parent: dir)
                        f.size = alloc
                        f.fileCount = 1
                        f.modified = modified
                        if alloc >= lookUpLastUsedFrom { f.lastUsed = Self.lastUsed(dirPath + "/" + name) }
                        dir.children.append(f)
                    }
                }
            }
        }

        state.lock.lock()
        state.filesSeen += files
        state.bytesSeen += bytes
        state.lastPath = dirPath
        state.lock.unlock()
        return subdirs
    }

    /// Spotlight's "last opened" date. macOS doesn't keep access times reliably.
    static func lastUsed(_ path: String) -> Date? {
        guard let item = MDItemCreate(kCFAllocatorDefault, path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}
