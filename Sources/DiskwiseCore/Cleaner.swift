import Foundation

/// One planned step. The dry run and the real run both execute from the same `[PlannedStep]`,
/// so the dry run can't drift from what actually happens.
public struct PlannedStep: Codable, Sendable, Identifiable {
    public var id: String { path }
    public var path: String
    public var action: CleanAction
    public var expectedBytes: Int64
    public var cost: CostLabel
}

public struct CleanupRecord: Codable, Sendable {
    public var date: Date
    public var path: String
    public var action: String
    public var bytesBefore: Int64
    public var bytesFreed: Int64
    public var cost: String
    public var checks: [CheckResult]
    public var succeeded: Bool
    public var message: String?
    public var dryRun: Bool
}

public final class Cleaner: @unchecked Sendable {
    public let logURL: URL

    public init(logURL: URL = Cleaner.defaultLogURL) {
        self.logURL = logURL
    }

    public static var supportDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diskwise", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var defaultLogURL: URL { supportDirectory.appendingPathComponent("cleanup-log.jsonl") }

    /// Removes local copies of cloud-synced files (iCloud Drive and File Provider folders such as
    /// Google Drive), the same request Finder's "Remove Download" makes. Returns (evicted, failed, firstError).
    public static func evict(under path: String) -> (Int, Int, String?) {
        let fm = FileManager.default
        var ok = 0, failed = 0
        var firstError: String?
        let root = URL(fileURLWithPath: path)
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else {
            return (0, 1, "Couldn't list the folder.")
        }
        for case let url as URL in e {
            guard (try? url.resourceValues(forKeys: Set(keys)).isRegularFile) == true else { continue }
            do { try fm.evictUbiquitousItem(at: url); ok += 1 }
            catch { failed += 1; if firstError == nil { firstError = error.localizedDescription } }
            if failed > 50 && ok == 0 { break } // provider doesn't support it; stop early
        }
        return (ok, failed, firstError)
    }

    /// Builds the plan. Blocked items are left out; Loss items always go to the Trash.
    public func plan(_ items: [ReviewItem]) -> [PlannedStep] {
        items.filter { !$0.isBlocked }.map { item in
            var action = item.classification.action
            if item.effectiveCost == .loss, case .delete = action { action = .trash }
            if item.classification.kind == .gitWorktree, item.effectiveCost == .loss { action = .trash }
            if case let .command(exe, args, _) = action, item.classification.kind == .gitWorktree,
               let main = Git.mainWorktree(of: item.path) {
                action = .command(executable: exe, arguments: args, workingDirectory: main)
            }
            return PlannedStep(path: item.path, action: action, expectedBytes: item.reclaimable, cost: item.effectiveCost)
        }
    }

    /// Executes the plan (or only describes it with `dryRun`) and appends every step to the log.
    public func execute(_ steps: [PlannedStep], reviews: [ReviewItem], dryRun: Bool,
                        onStep: (@Sendable (PlannedStep, CleanupRecord) -> Void)? = nil) -> [CleanupRecord] {
        let checksByPath = Dictionary(reviews.map { ($0.path, $0.checks) }, uniquingKeysWith: { a, _ in a })
        var records: [CleanupRecord] = []
        for step in steps {
            let before = Self.volumeAvailable(for: (step.path as NSString).deletingLastPathComponent)
            var ok = true
            var message: String?
            let isVirtual = step.path.contains("/#")
            if !dryRun && !isVirtual && !FileManager.default.fileExists(atPath: step.path) {
                ok = false; message = "No longer exists; skipped."
            } else if !dryRun {
                switch step.action {
                case .trash:
                    do { try FileManager.default.trashItem(at: URL(fileURLWithPath: step.path), resultingItemURL: nil) }
                    catch { ok = false; message = error.localizedDescription }
                case .delete:
                    do { try FileManager.default.removeItem(atPath: step.path) }
                    catch { ok = false; message = error.localizedDescription }
                case let .command(exe, args, cwd):
                    if let out = Shell.run(exe, args, cwd: cwd, timeout: 600) {
                        ok = out.status == 0
                        message = (ok ? out.stdout : out.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(separator: "\n").suffix(3).joined(separator: "\n")
                    } else {
                        ok = false; message = "Couldn't run \(exe)."
                    }
                case .evict:
                    let (n, bad, err) = Cleaner.evict(under: step.path)
                    ok = n > 0
                    message = ok ? "\(n) file(s) made online-only\(bad > 0 ? ", \(bad) skipped" : "")."
                        : "This provider didn't accept the request (\(err ?? "unknown error")). Use its own settings to make files online-only."
                case .none:
                    ok = false; message = "No action for this item."
                }
            }
            let after = Self.volumeAvailable(for: (step.path as NSString).deletingLastPathComponent)
            let freed = dryRun ? step.expectedBytes : max(0, after - before)
            let record = CleanupRecord(date: Date(), path: step.path, action: step.action.summary,
                                       bytesBefore: step.expectedBytes, bytesFreed: freed,
                                       cost: step.cost.title, checks: checksByPath[step.path] ?? [],
                                       succeeded: ok, message: message, dryRun: dryRun)
            records.append(record)
            append(record)
            onStep?(step, record)
        }
        return records
    }

    public func history() -> [CleanupRecord] {
        guard let data = try? Data(contentsOf: logURL) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? dec.decode(CleanupRecord.self, from: Data($0)) }
    }

    private func append(_ r: CleanupRecord) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard var line = try? enc.encode(r) else { return }
        line.append(UInt8(ascii: "\n"))
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    /// Free bytes on the volume holding `path` ("important usage" capacity counts purgeable space).
    public static func volumeAvailable(for path: String) -> Int64 {
        let url = URL(fileURLWithPath: path)
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(v?.volumeAvailableCapacity ?? 0)
    }
}

/// Used-minus-scanned accounting, like DaisyDisk's "hidden space".
public struct VolumeSummary: Sendable {
    public var total: Int64
    public var available: Int64
    public var availableIncludingPurgeable: Int64
    public var used: Int64 { total - available }
    public var purgeable: Int64 { max(0, availableIncludingPurgeable - available) }

    public static func forPath(_ path: String) -> VolumeSummary? {
        let url = URL(fileURLWithPath: path)
        guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                                        .volumeAvailableCapacityForImportantUsageKey]),
              let total = v.volumeTotalCapacity, let avail = v.volumeAvailableCapacity else { return nil }
        return VolumeSummary(total: Int64(total), available: Int64(avail),
                             availableIncludingPurgeable: v.volumeAvailableCapacityForImportantUsage ?? Int64(avail))
    }
}
