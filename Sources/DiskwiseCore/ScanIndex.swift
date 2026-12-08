import Foundation
import SQLite3

/// Saves scans to SQLite so a relaunch shows the last scan instantly (dated, read-only until the
/// user presses Rescan) and two scans can be compared. Only folders of 1 MB or more and the large
/// files the scanner kept are stored; smaller folders are already counted in their parents.
public final class ScanIndex: @unchecked Sendable {
    public struct SavedScan: Sendable, Identifiable, Equatable {
        public let id: Int64
        public let root: String
        public let finishedAt: Date
        public let files: Int
        public let duration: TimeInterval
        public let total: Int64
    }

    public struct Change: Sendable, Identifiable {
        public var id: String { path }
        public let path: String
        public let before: Int64
        public let after: Int64
        public var delta: Int64 { after - before }
    }

    private var db: OpaquePointer?
    public let url: URL
    public var keepPerRoot = 5
    public var minimumNodeSize: Int64 = 1_000_000

    public init(url: URL = Cleaner.supportDirectory.appendingPathComponent("index.sqlite")) throws {
        self.url = url
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS scans(id INTEGER PRIMARY KEY, root TEXT NOT NULL, finished REAL NOT NULL,
              files INTEGER NOT NULL, duration REAL NOT NULL, total INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS nodes(scan INTEGER NOT NULL REFERENCES scans(id) ON DELETE CASCADE,
              id INTEGER NOT NULL, parent INTEGER, name TEXT NOT NULL, dir INTEGER NOT NULL, size INTEGER NOT NULL,
              shared INTEGER NOT NULL, hidden INTEGER NOT NULL, files INTEGER NOT NULL, mtime REAL, used REAL,
              markers TEXT, PRIMARY KEY(scan, id)) WITHOUT ROWID;
            """)
    }

    deinit { sqlite3_close(db) }

    // MARK: Save

    @discardableResult
    public func save(_ r: ScanResult) throws -> Int64 {
        try exec("BEGIN")
        do {
            let scanID = try insertScan(r)
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO nodes VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            func store(_ n: FileNode, parent: Int?) {
                guard !n.isVirtual, n.parent == nil || n.size >= minimumNodeSize || !n.isDirectory else { return }
                sqlite3_reset(stmt)
                sqlite3_bind_int64(stmt, 1, scanID)
                sqlite3_bind_int64(stmt, 2, Int64(n.id))
                if let parent { sqlite3_bind_int64(stmt, 3, Int64(parent)) } else { sqlite3_bind_null(stmt, 3) }
                sqlite3_bind_text(stmt, 4, n.name, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 5, n.isDirectory ? 1 : 0)
                sqlite3_bind_int64(stmt, 6, n.size)
                sqlite3_bind_int64(stmt, 7, n.sharedBytes)
                sqlite3_bind_int64(stmt, 8, n.hiddenBytes)
                sqlite3_bind_int64(stmt, 9, Int64(n.fileCount))
                bindDate(stmt, 10, n.modified)
                bindDate(stmt, 11, n.lastUsed)
                if n.markers.isEmpty { sqlite3_bind_null(stmt, 12) } else { sqlite3_bind_text(stmt, 12, n.markers.sorted().joined(separator: "\n"), -1, SQLITE_TRANSIENT) }
                sqlite3_step(stmt)
                for c in n.children { store(c, parent: n.id) }
            }
            store(r.root, parent: nil)
            try prune(root: r.root.name)
            try exec("COMMIT")
            return scanID
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func insertScan(_ r: ScanResult) throws -> Int64 {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO scans(root, finished, files, duration, total) VALUES(?,?,?,?,?)", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, r.root.name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, r.finishedAt.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 3, Int64(r.filesSeen))
        sqlite3_bind_double(stmt, 4, r.duration)
        sqlite3_bind_int64(stmt, 5, r.root.size)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        return sqlite3_last_insert_rowid(db)
    }

    private func prune(root: String) throws {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM scans WHERE root = ? AND id NOT IN (SELECT id FROM scans WHERE root = ? ORDER BY finished DESC LIMIT ?)", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, root, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, root, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 3, Int32(keepPerRoot))
        sqlite3_step(stmt)
    }

    // MARK: Load

    public func scans(root: String? = nil) -> [SavedScan] {
        var stmt: OpaquePointer?
        let sql = root == nil ? "SELECT id, root, finished, files, duration, total FROM scans ORDER BY finished DESC"
            : "SELECT id, root, finished, files, duration, total FROM scans WHERE root = ? ORDER BY finished DESC"
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        if let root { sqlite3_bind_text(stmt, 1, root, -1, SQLITE_TRANSIENT) }
        var out: [SavedScan] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(SavedScan(id: sqlite3_column_int64(stmt, 0), root: String(cString: sqlite3_column_text(stmt, 1)),
                                 finishedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                                 files: Int(sqlite3_column_int64(stmt, 3)), duration: sqlite3_column_double(stmt, 4),
                                 total: sqlite3_column_int64(stmt, 5)))
        }
        return out
    }

    public var latest: SavedScan? { scans().first }

    /// Rebuilds the tree of a saved scan. Classification is not stored; run the classifier again.
    public func load(_ scan: SavedScan) -> ScanResult? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT id, parent, name, dir, size, shared, hidden, files, mtime, used, markers FROM nodes WHERE scan = ? ORDER BY id", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, scan.id)
        var byID: [Int: FileNode] = [:]
        var root: FileNode?
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(stmt, 0))
            let parent = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : byID[Int(sqlite3_column_int64(stmt, 1))]
            let n = FileNode(id: id, name: String(cString: sqlite3_column_text(stmt, 2)), isDirectory: sqlite3_column_int(stmt, 3) == 1, parent: parent)
            n.size = sqlite3_column_int64(stmt, 4)
            n.sharedBytes = sqlite3_column_int64(stmt, 5)
            n.hiddenBytes = sqlite3_column_int64(stmt, 6)
            n.fileCount = Int(sqlite3_column_int64(stmt, 7))
            n.modified = columnDate(stmt, 8)
            n.lastUsed = columnDate(stmt, 9)
            if let m = sqlite3_column_text(stmt, 10) { n.markers = Set(String(cString: m).split(separator: "\n").map(String.init)) }
            parent?.children.append(n)
            byID[id] = n
            if root == nil && parent == nil { root = n }
        }
        guard let root else { return nil }
        root.sortChildrenBySize()
        return ScanResult(root: root, filesSeen: scan.files, unreadable: [], duration: scan.duration, finishedAt: scan.finishedAt)
    }

    /// Folders that grew or shrank most between two scans of the same root, at most `depth` levels down.
    public func compare(from a: SavedScan, to b: SavedScan, depth: Int = 4, limit: Int = 20) -> [Change] {
        guard let ra = load(a)?.root, let rb = load(b)?.root else { return [] }
        func sizes(_ root: FileNode) -> [String: Int64] {
            var out: [String: Int64] = [:]
            func visit(_ n: FileNode, _ path: String, _ d: Int) {
                guard n.isDirectory, d <= depth else { return }
                out[path] = n.size
                for c in n.children { visit(c, path + "/" + c.name, d + 1) }
            }
            visit(root, root.name, 0)
            return out
        }
        let sa = sizes(ra), sb = sizes(rb)
        let all = Set(sa.keys).union(sb.keys)
        let changes = all.map { Change(path: $0, before: sa[$0] ?? 0, after: sb[$0] ?? 0) }.filter { $0.delta != 0 }
        // Prefer the deepest folder that explains a change: drop parents whose change equals a child's.
        return changes.sorted { abs($0.delta) > abs($1.delta) }
            .filter { c in !changes.contains { $0.path.hasPrefix(c.path + "/") && $0.delta == c.delta } }
            .prefix(limit).map { $0 }
    }

    // MARK: SQLite helpers

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(err)
            throw NSError(domain: "ScanIndex", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func bindDate(_ stmt: OpaquePointer?, _ i: Int32, _ d: Date?) {
        if let d { sqlite3_bind_double(stmt, i, d.timeIntervalSince1970) } else { sqlite3_bind_null(stmt, i) }
    }

    private func columnDate(_ stmt: OpaquePointer?, _ i: Int32) -> Date? {
        sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, i))
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
