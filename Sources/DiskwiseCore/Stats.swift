import Foundation

/// Opt-in anonymous usage stats. Off by default. Payloads hold only buckets, kinds, cost labels
/// and rule ids: never paths, names or questions. See stats/README.md for what the server keeps.
public enum Stats {
    public static let enabledKey = "statsEnabled"
    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    public struct Event: Codable, Sendable, Equatable {
        public var name: String
        public var files: String?
        public var bytes: String?
        public var seconds: String?
        public var kind: String?
        public var cost: String?
        public var rule: String?
        public var items: Int?
        public var freed: String?

        public init(name: String, files: String? = nil, bytes: String? = nil, seconds: String? = nil, kind: String? = nil,
                    cost: String? = nil, rule: String? = nil, items: Int? = nil, freed: String? = nil) {
            self.name = name; self.files = files; self.bytes = bytes; self.seconds = seconds; self.kind = kind
            self.cost = cost; self.rule = rule; self.items = items; self.freed = freed
        }
    }

    public struct Payload: Codable, Sendable, Equatable {
        public var v = 1
        public var app: String
        public var os: String
        public var events: [Event]
    }

    public static func filesBucket(_ n: Int) -> String {
        switch n { case ..<10_000: "<10K"; case ..<100_000: "10K-100K"; case ..<1_000_000: "100K-1M"; case ..<10_000_000: "1M-10M"; default: "10M+" }
    }

    public static func bytesBucket(_ b: Int64) -> String {
        switch b { case ..<1_000_000_000: "<1GB"; case ..<10_000_000_000: "1-10GB"; case ..<100_000_000_000: "10-100GB"
        case ..<1_000_000_000_000: "100GB-1TB"; default: "1TB+" }
    }

    public static func secondsBucket(_ s: TimeInterval) -> String {
        switch s { case ..<10: "<10"; case ..<30: "10-30"; case ..<60: "30-60"; case ..<120: "60-120"; default: "120+" }
    }

    public static func scanEvent(_ r: ScanResult) -> Event {
        Event(name: "scan", files: filesBucket(r.filesSeen), bytes: bytesBucket(r.root.size), seconds: secondsBucket(r.duration))
    }

    /// One event per (kind, cost, rule) group of succeeded cleanups.
    public static func cleanEvents(_ records: [CleanupRecord], reviews: [ReviewItem]) -> [Event] {
        let byPath = Dictionary(reviews.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var groups: [String: (ReviewItem, Int, Int64)] = [:]
        for r in records where r.succeeded && !r.dryRun {
            guard let item = byPath[r.path] else { continue }
            let key = "\(item.classification.kind.rawValue)|\(item.effectiveCost.title)|\(item.classification.ruleID)"
            let g = groups[key] ?? (item, 0, 0)
            groups[key] = (item, g.1 + 1, g.2 + r.bytesFreed)
        }
        return groups.values.map { item, n, freed in
            Event(name: "clean", kind: item.classification.kind.rawValue, cost: item.effectiveCost.title,
                  rule: String(item.classification.ruleID.prefix(48)), items: n, freed: bytesBucket(freed))
        }
    }

    public static func payload(_ events: [Event], appVersion: String) -> Payload {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return Payload(app: appVersion, os: "\(v.majorVersion).\(v.minorVersion)", events: events)
    }

    /// Sends only when the user opted in and an endpoint is configured. Failures are ignored.
    public static func send(_ events: [Event], appVersion: String, endpoint: URL?) async {
        guard isEnabled, let endpoint, !events.isEmpty else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(payload(Array(events.prefix(50)), appVersion: appVersion))
        req.timeoutInterval = 10
        _ = try? await URLSession(configuration: .ephemeral).data(for: req)
    }
}
