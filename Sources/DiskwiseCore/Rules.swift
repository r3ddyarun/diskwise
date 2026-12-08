import CryptoKit
import Foundation

/// One classifier rule, loaded from `rules.json` (bundled) or the signed remote feed.
/// First matching rule wins. Safety-critical logic (protected paths, git worktrees, the
/// hard floor for remote rules) stays in Swift and can't be changed by a rule file.
public struct Rule: Codable, Sendable, Equatable {
    public struct Match: Codable, Sendable, Equatable {
        /// Folder or file name is one of these.
        public var names: [String]?
        /// Name ends with one of these (".dmg").
        public var nameSuffixes: [String]?
        /// Exact path, "~/..." relative to home or absolute.
        public var path: String?
        /// Direct child of this path.
        public var childOf: String?
        /// Anywhere strictly below this path.
        public var under: String?
        /// Not anywhere below this path.
        public var notUnder: String?
        /// Parent folder contains one of these marker files.
        public var parentMarkersAny: [String]?
        /// The folder itself contains one of these marker files.
        public var markersAny: [String]?
        /// Parent folder name is not one of these (nested node_modules).
        public var notParentNames: [String]?
        /// Applies to files instead of folders.
        public var files: Bool?
        /// Applies to both files and folders.
        public var any: Bool?
        /// Last opened (Spotlight) or modified at least this many days ago.
        public var unusedDays: Int?
        /// At least this many bytes.
        public var minBytes: Int64?
    }

    public struct Action: Codable, Sendable, Equatable {
        /// "delete", "trash", "command", "evict" or "none".
        public var type: String
        /// For "command": executable name resolved on PATH, then arguments. "$path" is replaced by the item's path.
        public var command: [String]?
        /// For "command": "$parent", "$self" or nil.
        public var cwd: String?
    }

    public var id: String
    public var match: Match
    public var kind: String
    public var cost: String
    /// Literal owner, or "$parent" (project folder name) or "$name".
    public var owner: String?
    public var explanation: String
    public var restore: String?
    /// Marker file in the parent → restore command; first listed match wins.
    public var restoreByParentMarker: [[String]]?
    public var action: Action
    public var container: Bool?
}

public struct RuleSet: Codable, Sendable {
    public var version: Int
    public var rules: [Rule]

    public enum Origin: String, Sendable { case bundled, remote }
}

/// A rule set plus where it came from; remote rules are held to the hard floor.
public struct LoadedRules: Sendable {
    public let set: RuleSet
    public let origin: RuleSet.Origin

    public static func bundled() -> LoadedRules {
        guard let url = Bundle.module.url(forResource: "rules", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let set = try? JSONDecoder().decode(RuleSet.self, from: data) else {
            return LoadedRules(set: RuleSet(version: 0, rules: []), origin: .bundled)
        }
        return LoadedRules(set: set, origin: .bundled)
    }

    /// The newest valid rule set: the cached remote feed if its signature checks out and it is
    /// newer than the bundled one, otherwise the bundled rules.
    public static func current(feed: RulesFeed = RulesFeed()) -> LoadedRules {
        let b = bundled()
        if feed.isEnabled, let remote = feed.cachedVerified(), remote.version > b.set.version {
            return LoadedRules(set: remote, origin: .remote)
        }
        return b
    }
}

// MARK: - Hard floor

/// Rules no rule file can override.
public enum HardFloor {
    static let protectedSystem = ["/System", "/usr", "/bin", "/sbin", "/private/var/db", "/Library/Apple"]
    static let protectedHome = ["~/Library/Keychains", "~/Library/Mail", "~/Library/Messages", "~/Library/Accounts",
                                "~/Library/Cookies", "~/Library/Safari", "~/Library/Calendars", "~/Library/Photos",
                                "~/Library/Mobile Documents"]
    /// iCloud Drive's own folder is allowed for "make online-only" only.
    static let iCloudDrive = "~/Library/Mobile Documents/com~apple~CloudDocs"
    /// Remote rules may never match these folders or anything inside them, nor the home folder's top level.
    static let personalRoots = ["~/Documents", "~/Desktop", "~/Pictures", "~/Movies", "~/Music"]

    public static func isProtected(path: String, rel: String, name: String) -> Bool {
        if protectedSystem.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        if rel == iCloudDrive { return false }
        if protectedHome.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) { return true }
        return name.hasSuffix(".photoslibrary") || name.hasSuffix(".musiclibrary") || name.hasSuffix(".keychain-db")
    }

    /// True when a protected location lives *inside* this folder, so no rule may claim the folder whole.
    public static func containsProtected(path: String, rel: String) -> Bool {
        if path == "/" { return true }
        if protectedSystem.contains(where: { $0.hasPrefix(path + "/") }) { return true }
        return protectedHome.contains { rel == "~" || $0.hasPrefix(rel + "/") }
    }

    /// Whether a remote rule is allowed to classify this item at all.
    public static func remoteMayTouch(rel: String) -> Bool {
        let parts = rel.split(separator: "/")
        if rel == "~" || (parts.first == "~" && parts.count <= 2) { return false }
        return !personalRoots.contains { rel == $0 || rel.hasPrefix($0 + "/") }
    }
}

// MARK: - Remote feed

/// Downloads `rules.json` + `rules.json.sig` (base64 Ed25519 over the raw bytes), verifies the
/// signature against the public key compiled into the app, and caches it. Never runs a scan.
public struct RulesFeed: Sendable {
    /// Public half of the rules signing key (see scripts/rules-sign.swift). Separate from Sparkle's key.
    public static let publicKeyBase64 = "2piglqAVN/eZ6gX/AEfXbwfDSuW75xCHXaa/+JUJu9E="
    public static let defaultURL = URL(string: "https://github.com/r3ddyarun/diskwise/releases/latest/download/rules.json")!

    public var url: URL
    public var cacheDir: URL
    public var publicKey: String

    public init(url: URL? = nil, cacheDir: URL? = nil, publicKey: String = RulesFeed.publicKeyBase64) {
        let d = UserDefaults.standard
        self.url = url ?? d.string(forKey: "rulesFeedURL").flatMap(URL.init(string:)) ?? Self.defaultURL
        self.cacheDir = cacheDir ?? Cleaner.supportDirectory
        self.publicKey = publicKey
    }

    public var isEnabled: Bool { UserDefaults.standard.object(forKey: "rulesFeedEnabled") as? Bool ?? true }

    var cachedRules: URL { cacheDir.appendingPathComponent("rules-remote.json") }
    var cachedSig: URL { cacheDir.appendingPathComponent("rules-remote.json.sig") }

    public static func verify(data: Data, signatureBase64: String, publicKeyBase64: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let sig = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return key.isValidSignature(sig, for: data)
    }

    public func cachedVerified() -> RuleSet? {
        guard let data = try? Data(contentsOf: cachedRules),
              let sig = try? String(contentsOf: cachedSig, encoding: .utf8),
              Self.verify(data: data, signatureBase64: sig, publicKeyBase64: publicKey) else { return nil }
        return try? JSONDecoder().decode(RuleSet.self, from: data)
    }

    public enum UpdateResult: Sendable, Equatable { case updated(Int), unchanged(Int), rejected(String), failed(String), disabled }

    /// Fetches the feed; installs it only if the signature verifies and the version is newer.
    public func update(session: URLSession = .shared) async -> UpdateResult {
        guard isEnabled else { return .disabled }
        do {
            let (data, r1) = try await session.data(from: url)
            let (sigData, r2) = try await session.data(from: url.appendingPathExtension("sig"))
            guard (r1 as? HTTPURLResponse)?.statusCode == 200, (r2 as? HTTPURLResponse)?.statusCode == 200 else {
                return .failed("Feed not reachable")
            }
            let sig = String(decoding: sigData, as: UTF8.self)
            guard Self.verify(data: data, signatureBase64: sig, publicKeyBase64: publicKey) else {
                return .rejected("Signature didn't verify; kept the current rules")
            }
            let set = try JSONDecoder().decode(RuleSet.self, from: data)
            let current = LoadedRules.current(feed: self).set.version
            guard set.version > current else { return .unchanged(current) }
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try data.write(to: cachedRules, options: .atomic)
            try Data(sig.utf8).write(to: cachedSig, options: .atomic)
            return .updated(set.version)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
