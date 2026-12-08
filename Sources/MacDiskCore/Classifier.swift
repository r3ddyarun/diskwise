import Foundation

/// Tags folders with a kind and a cost label. Rules match on path and on marker files the
/// scanner saw; anything unmatched stays untagged rather than guessed.
public struct Classifier: Sendable {
    public let home: String

    public init(home: String = NSHomeDirectory()) {
        self.home = (home as NSString).standardizingPath
    }

    /// Classifies every folder below `root`. Once a folder is tagged its subtree is not
    /// classified again, except protected paths and worktrees, which always win.
    public func classifyTree(_ root: FileNode) {
        root.walk { node in
            guard node.isDirectory || node.size > 0 else { return false }
            if let c = classify(node) {
                node.classification = c
                // App data folders often hide cheaper things (Electron caches, VM images); keep looking.
                return c.kind == .appData
            }
            return node.isDirectory
        }
    }

    /// Top-most classified items, largest first, plus classified items inside app data folders.
    /// These are the cleanup candidates.
    public func candidates(in root: FileNode, minimumSize: Int64 = 1_000_000) -> [FileNode] {
        var out: [FileNode] = []
        root.walk { node in
            if let c = node.classification {
                if node.size >= minimumSize { out.append(node) }
                return c.kind == .appData
            }
            return true
        }
        return out.sorted { $0.size > $1.size }
    }

    // MARK: - Rules

    public func classify(_ node: FileNode) -> Classification? {
        let path = node.path
        let name = node.name
        let parentMarkers = node.parent?.markers ?? []
        let rel = path.hasPrefix(home + "/") ? "~/" + path.dropFirst(home.count + 1) : path

        // Never offered.
        if isProtected(path: path, rel: rel, name: name) {
            return Classification(kind: .protected, cost: .loss,
                                  explanation: "System or personal data store. MacDisk never offers this for cleanup.",
                                  action: .none)
        }

        guard node.isDirectory else {
            if name.hasSuffix(".dmg") || name.hasSuffix(".pkg") || name.hasSuffix(".xip") {
                return Classification(kind: .unknown, cost: .redownload,
                                      explanation: "Installer image. Usually safe once the app is installed.",
                                      restore: "Download again from the vendor", action: .trash)
            }
            return nil
        }

        // Git worktrees: a `.git` *file* (not folder) pointing at the main repo.
        if node.markers.contains(".git") {
            return Classification(kind: .gitWorktree, cost: .rebuild, owner: name,
                                  explanation: "Linked git worktree. Safe to remove only when it has no uncommitted changes; the branch stays in the main repo.",
                                  restore: "git worktree add <path> <branch>",
                                  action: .command(executable: "/usr/bin/git", arguments: ["worktree", "remove", path],
                                                   workingDirectory: nil))
        }

        // --- Build output inside projects
        switch name {
        case "node_modules" where !(node.parent?.name == "node_modules"):
            let pm = parentMarkers.contains("pnpm-lock.yaml") ? "pnpm install"
                : parentMarkers.contains("yarn.lock") ? "yarn install" : "npm install"
            return Classification(kind: .buildOutput, cost: .rebuild, owner: projectName(node),
                                  explanation: "JavaScript dependencies installed for this project.",
                                  restore: pm, action: .delete)
        case _ where name == ".venv" || name == "venv" || (name == "env" && node.markers.contains("pyvenv.cfg")):
            let cmd = parentMarkers.contains("uv.lock") ? "uv sync" : "python -m venv .venv && pip install -r requirements.txt"
            return Classification(kind: .buildOutput, cost: .rebuild, owner: projectName(node),
                                  explanation: "Python virtual environment for this project.",
                                  restore: cmd, action: .delete)
        case "target" where parentMarkers.contains("Cargo.toml"):
            return Classification(kind: .buildOutput, cost: .rebuild, owner: projectName(node),
                                  explanation: "Rust build output. Incremental builds start from scratch after removal.",
                                  restore: "cargo build",
                                  action: .command(executable: "/usr/bin/env", arguments: ["cargo", "clean"],
                                                   workingDirectory: node.parent?.path))
        case ".next", ".nuxt", ".turbo", ".svelte-kit", ".parcel-cache", ".angular":
            return Classification(kind: .buildOutput, cost: .free, owner: projectName(node),
                                  explanation: "Framework build cache, rebuilt on the next dev or build run.",
                                  restore: "npm run build", action: .delete)
        case "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox":
            return Classification(kind: .buildOutput, cost: .free, owner: projectName(node),
                                  explanation: "Python tool cache, recreated automatically.", action: .delete)
        case ".build" where parentMarkers.contains("Package.swift"):
            return Classification(kind: .buildOutput, cost: .rebuild, owner: projectName(node),
                                  explanation: "Swift Package Manager build output.",
                                  restore: "swift build", action: .delete)
        case ".gradle" where !rel.hasPrefix("~/.gradle"), "build" where parentMarkers.contains("build.gradle") || parentMarkers.contains("build.gradle.kts"):
            return Classification(kind: .buildOutput, cost: .rebuild, owner: projectName(node),
                                  explanation: "Gradle build output for this project.",
                                  restore: "./gradlew build", action: .delete)
        case "Pods" where parentMarkers.contains("Podfile"):
            return Classification(kind: .buildOutput, cost: .rebuild, owner: projectName(node),
                                  explanation: "CocoaPods dependencies.", restore: "pod install", action: .delete)
        default: break
        }

        if node.markers.contains("CACHEDIR.TAG") {
            return Classification(kind: .packageCache, cost: .free,
                                  explanation: "Folder marked as a cache by the tool that made it (CACHEDIR.TAG).",
                                  action: .delete)
        }

        // --- Fixed locations
        for rule in Self.locationRules where rule.matches(rel) {
            return rule.classification(path)
        }

        // Electron/Chromium caches inside any app's support folder.
        if rel.hasPrefix("~/Library/Application Support/"),
           ["Cache", "Code Cache", "GPUCache", "CachedData", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache", "Service Worker", "CachedExtensionVSIXs"].contains(name) {
            return Classification(kind: .appCache, cost: .free, owner: appName(rel),
                                  explanation: "Browser-engine cache inside an app. Quit the app before removing.",
                                  action: .delete)
        }

        // App caches: ~/Library/Caches/<bundle-id>
        if node.parent?.path == home + "/Library/Caches" {
            return Classification(kind: .appCache, cost: .free, owner: name,
                                  explanation: "Cache folder for \(name). Apps rebuild these as needed.",
                                  action: .delete)
        }
        if node.parent?.path == home + "/Library/Application Support" {
            return Classification(kind: .appData, cost: .loss, owner: name,
                                  explanation: "Settings and data for \(name). May hold things that exist nowhere else.",
                                  action: .trash)
        }
        if node.parent?.path == home + "/Library/Containers" || node.parent?.path == home + "/Library/Group Containers" {
            return Classification(kind: .appData, cost: .loss, owner: name,
                                  explanation: "Sandboxed app container. Removing it resets the app.",
                                  action: .trash)
        }

        // A plain repo, untagged as a whole: we descend so its build output is found.
        return nil
    }

    // MARK: - Helpers

    func isProtected(path: String, rel: String, name: String) -> Bool {
        let protectedPrefixes = ["/System", "/usr", "/bin", "/sbin", "/private/var/db", "/Library/Apple"]
        if protectedPrefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        let protectedHome = ["~/Library/Keychains", "~/Library/Mail", "~/Library/Messages",
                             "~/Library/Mobile Documents", "~/Library/Accounts", "~/Library/Cookies",
                             "~/Library/Safari", "~/Library/Calendars", "~/Library/Photos"]
        if protectedHome.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) { return true }
        return name.hasSuffix(".photoslibrary") || name.hasSuffix(".musiclibrary")
    }

    func projectName(_ node: FileNode) -> String? {
        node.parent?.name
    }

    func appName(_ rel: String) -> String? {
        let parts = rel.split(separator: "/")
        return parts.count > 3 ? String(parts[3]) : nil
    }

    // MARK: - Location rules

    struct LocationRule: Sendable {
        let pattern: String // "~/Library/Developer/Xcode/DerivedData" or with trailing "*"
        let kind: ItemKind
        let cost: CostLabel
        let owner: String?
        let explanation: String
        let restore: String?
        let command: [String]?

        func matches(_ rel: String) -> Bool {
            if pattern.hasSuffix("*") {
                let prefix = String(pattern.dropLast())
                return rel.hasPrefix(prefix) && !rel.dropFirst(prefix.count).contains("/")
            }
            return rel == pattern
        }

        func classification(_ path: String) -> Classification {
            let action: CleanAction
            if let command {
                action = .command(executable: "/usr/bin/env", arguments: command, workingDirectory: nil)
            } else {
                action = (cost == .free || cost == .rebuild) ? .delete : .trash
            }
            return Classification(kind: kind, cost: cost, owner: owner, explanation: explanation,
                                  restore: restore, action: action)
        }
    }

    static let locationRules: [LocationRule] = [
        // Xcode
        .init(pattern: "~/Library/Developer/Xcode/DerivedData", kind: .xcode, cost: .free, owner: "Xcode",
              explanation: "Xcode build products and indexes. Rebuilt on the next build.", restore: "Build in Xcode", command: nil),
        .init(pattern: "~/Library/Developer/Xcode/Archives", kind: .xcode, cost: .loss, owner: "Xcode",
              explanation: "Archived app builds, including dSYMs needed to symbolicate crash reports for shipped versions.", restore: nil, command: nil),
        .init(pattern: "~/Library/Developer/Xcode/iOS DeviceSupport", kind: .xcode, cost: .redownload, owner: "Xcode",
              explanation: "Debug symbols copied from devices you've connected. Copied again when you reconnect.", restore: "Reconnect the device", command: nil),
        .init(pattern: "~/Library/Developer/Xcode/watchOS DeviceSupport", kind: .xcode, cost: .redownload, owner: "Xcode",
              explanation: "Debug symbols copied from paired watches.", restore: "Reconnect the device", command: nil),
        .init(pattern: "~/Library/Developer/CoreSimulator/Devices", kind: .xcode, cost: .rebuild, owner: "Simulator",
              explanation: "Simulator devices and the apps installed on them. Deleting unavailable devices is free.",
              restore: "Create devices in Xcode", command: ["xcrun", "simctl", "delete", "unavailable"]),
        .init(pattern: "~/Library/Developer/CoreSimulator/Caches", kind: .xcode, cost: .free, owner: "Simulator",
              explanation: "Simulator dyld and runtime caches.", restore: nil, command: nil),
        .init(pattern: "~/Library/Caches/com.apple.dt.Xcode", kind: .xcode, cost: .free, owner: "Xcode",
              explanation: "Xcode cache.", restore: nil, command: nil),

        // Package managers
        .init(pattern: "~/Library/Caches/Homebrew", kind: .packageCache, cost: .free, owner: "Homebrew",
              explanation: "Downloaded bottles and source archives.", restore: nil, command: ["brew", "cleanup", "--prune=all"]),
        .init(pattern: "~/.npm", kind: .packageCache, cost: .free, owner: "npm",
              explanation: "npm's package cache.", restore: nil, command: ["npm", "cache", "clean", "--force"]),
        .init(pattern: "~/Library/pnpm", kind: .packageCache, cost: .free, owner: "pnpm",
              explanation: "pnpm's content-addressed store. Projects hardlink into it, so removing it frees less than its size.", restore: nil, command: ["pnpm", "store", "prune"]),
        .init(pattern: "~/.local/share/pnpm", kind: .packageCache, cost: .free, owner: "pnpm",
              explanation: "pnpm's content-addressed store.", restore: nil, command: ["pnpm", "store", "prune"]),
        .init(pattern: "~/Library/Caches/Yarn", kind: .packageCache, cost: .free, owner: "Yarn",
              explanation: "Yarn's package cache.", restore: nil, command: ["yarn", "cache", "clean"]),
        .init(pattern: "~/.yarn/berry/cache", kind: .packageCache, cost: .free, owner: "Yarn",
              explanation: "Yarn Berry's global cache.", restore: nil, command: nil),
        .init(pattern: "~/.cache/uv", kind: .packageCache, cost: .free, owner: "uv",
              explanation: "uv's wheel and download cache. Fails while a uv process holds it open.", restore: nil, command: ["uv", "cache", "clean"]),
        .init(pattern: "~/Library/Caches/pip", kind: .packageCache, cost: .free, owner: "pip",
              explanation: "pip's download cache.", restore: nil, command: nil),
        .init(pattern: "~/Library/Caches/pypoetry", kind: .packageCache, cost: .free, owner: "Poetry",
              explanation: "Poetry's cache.", restore: nil, command: nil),
        .init(pattern: "~/.cargo/registry", kind: .packageCache, cost: .redownload, owner: "Cargo",
              explanation: "Downloaded crate sources and index.", restore: "Fetched on the next cargo build", command: nil),
        .init(pattern: "~/.cargo/git", kind: .packageCache, cost: .redownload, owner: "Cargo",
              explanation: "Git checkouts of crate dependencies.", restore: "Fetched on the next cargo build", command: nil),
        .init(pattern: "~/go/pkg/mod", kind: .packageCache, cost: .redownload, owner: "Go",
              explanation: "Go module cache.", restore: nil, command: ["go", "clean", "-modcache"]),
        .init(pattern: "~/Library/Caches/go-build", kind: .packageCache, cost: .free, owner: "Go",
              explanation: "Go build cache.", restore: nil, command: ["go", "clean", "-cache"]),
        .init(pattern: "~/.gradle/caches", kind: .packageCache, cost: .redownload, owner: "Gradle",
              explanation: "Gradle dependency and build cache.", restore: nil, command: nil),
        .init(pattern: "~/.m2/repository", kind: .packageCache, cost: .redownload, owner: "Maven",
              explanation: "Maven's local repository.", restore: nil, command: nil),
        .init(pattern: "~/Library/Caches/CocoaPods", kind: .packageCache, cost: .free, owner: "CocoaPods",
              explanation: "CocoaPods download cache.", restore: nil, command: ["pod", "cache", "clean", "--all"]),
        .init(pattern: "~/Library/Caches/org.swift.swiftpm", kind: .packageCache, cost: .free, owner: "SwiftPM",
              explanation: "Swift Package Manager repository cache.", restore: nil, command: nil),
        .init(pattern: "~/.bun/install/cache", kind: .packageCache, cost: .free, owner: "Bun",
              explanation: "Bun's package cache.", restore: nil, command: ["bun", "pm", "cache", "rm"]),

        // Toolchains
        .init(pattern: "~/.rustup/toolchains/*", kind: .toolchain, cost: .redownload, owner: "rustup",
              explanation: "An installed Rust toolchain.", restore: "rustup toolchain install <name>", command: nil),
        .init(pattern: "~/.nvm/versions/node/*", kind: .toolchain, cost: .redownload, owner: "nvm",
              explanation: "An installed Node.js version.", restore: "nvm install <version>", command: nil),
        .init(pattern: "~/.pyenv/versions/*", kind: .toolchain, cost: .redownload, owner: "pyenv",
              explanation: "An installed Python version.", restore: "pyenv install <version>", command: nil),
        .init(pattern: "~/.local/share/uv/python", kind: .toolchain, cost: .redownload, owner: "uv",
              explanation: "Python builds managed by uv.", restore: "Fetched by uv on demand", command: nil),

        // Docker
        .init(pattern: "~/Library/Containers/com.docker.docker", kind: .docker, cost: .rebuild, owner: "Docker",
              explanation: "Docker Desktop's disk image: images, build cache, containers and volumes. Pruning keeps volumes.",
              restore: "docker pull / docker build", command: ["docker", "system", "prune", "--all", "--force"]),
        .init(pattern: "~/.orbstack", kind: .docker, cost: .rebuild, owner: "OrbStack",
              explanation: "OrbStack's container and VM data.", restore: "docker pull / docker build", command: ["docker", "system", "prune", "--all", "--force"]),
        .init(pattern: "~/.colima", kind: .docker, cost: .rebuild, owner: "Colima",
              explanation: "Colima's VM disk.", restore: "docker pull / docker build", command: ["docker", "system", "prune", "--all", "--force"]),

        // AI models and assistants
        .init(pattern: "~/.cache/huggingface", kind: .aiModels, cost: .redownload, owner: "Hugging Face",
              explanation: "Downloaded models and datasets.", restore: "Downloaded again on first use", command: nil),
        .init(pattern: "~/.ollama/models", kind: .aiModels, cost: .redownload, owner: "Ollama",
              explanation: "Pulled Ollama models.", restore: "ollama pull <model>", command: nil),
        .init(pattern: "~/.lmstudio/models", kind: .aiModels, cost: .redownload, owner: "LM Studio",
              explanation: "Downloaded LM Studio models.", restore: "Download in LM Studio", command: nil),
        .init(pattern: "~/Library/Application Support/Claude/vm_bundles", kind: .aiModels, cost: .redownload, owner: "Claude",
              explanation: "Claude desktop's sandbox VM image. Downloaded again when a feature needs it. Quit Claude first.",
              restore: "Downloaded by Claude on demand", command: nil),

        // Cloud sync
        .init(pattern: "~/Library/CloudStorage/*", kind: .cloudSync, cost: .redownload, owner: nil,
              explanation: "Cloud-synced files. Free space by switching files to online-only in the provider's settings, not by deleting here.",
              restore: nil, command: nil),

        // Misc
        .init(pattern: "~/Library/Logs", kind: .logs, cost: .free, owner: nil,
              explanation: "App and system logs for your account.", restore: nil, command: nil),
        .init(pattern: "~/.Trash", kind: .trash, cost: .loss, owner: "Finder",
              explanation: "Items already in the Trash. Emptying it is permanent.", restore: nil, command: nil),
        .init(pattern: "~/Movies", kind: .media, cost: .loss, owner: nil,
              explanation: "Your videos.", restore: nil, command: nil),
        .init(pattern: "~/Music", kind: .media, cost: .loss, owner: nil,
              explanation: "Your music.", restore: nil, command: nil),
        .init(pattern: "~/Pictures", kind: .media, cost: .loss, owner: nil,
              explanation: "Your pictures.", restore: nil, command: nil),
    ]
}
