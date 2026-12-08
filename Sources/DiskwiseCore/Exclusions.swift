import Foundation

/// Folders never scanned or offered. Stored in UserDefaults; the defaults keep secrets out of the index.
public enum Exclusions {
    public static let defaults: [String] = [
        "~/.ssh", "~/.gnupg", "~/.aws", "~/.kube", "~/.docker/contexts", "~/.password-store",
        "~/Library/Group Containers/2BUA8C4S2C.com.1password",
        "~/Library/Containers/com.bitwarden.desktop",
    ]

    static let key = "exclusions"

    /// User-facing list, tilde form.
    public static var list: [String] {
        get { UserDefaults.standard.stringArray(forKey: key) ?? defaults }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Absolute paths for the scanner.
    public static var paths: Set<String> {
        Set(list.map { ($0 as NSString).expandingTildeInPath })
    }

    public static func add(_ path: String) {
        let t = (path as NSString).abbreviatingWithTildeInPath
        if !list.contains(t) { list.append(t) }
    }

    public static func remove(_ path: String) {
        list.removeAll { $0 == path }
    }

    public static func isExcluded(_ path: String) -> Bool {
        paths.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}
