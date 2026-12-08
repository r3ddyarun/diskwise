import Foundation

/// Splits Docker's disk image into separately priced items using the docker CLI:
/// build cache (Free), dangling images (Free), unused images (Re-download) and stopped
/// containers (Loss). Volumes are never offered.
public enum DockerInspector {
    public struct Usage: Sendable, Equatable {
        public var buildCacheReclaimable: Int64 = 0
        public var imagesReclaimable: Int64 = 0
        public var danglingImages: Int64 = 0
        public var stoppedContainers: Int64 = 0
        public var stoppedContainerCount = 0
    }

    /// Reads usage from a running daemon. Returns nil when docker isn't installed or not running.
    public static func usage() -> Usage? {
        guard let df = Shell.run("/usr/bin/env", ["docker", "system", "df", "--format", "{{json .}}"], timeout: 20),
              df.status == 0 else { return nil }
        var u = parseSystemDF(df.stdout)
        if let d = Shell.run("/usr/bin/env", ["docker", "images", "--filter", "dangling=true", "--format", "{{.Size}}"], timeout: 20),
           d.status == 0 {
            u.danglingImages = d.stdout.split(separator: "\n").reduce(0) { $0 + parseSize(String($1)) }
        }
        if let c = Shell.run("/usr/bin/env", ["docker", "ps", "-a", "--filter", "status=exited", "--filter", "status=created",
                                               "--format", "{{.Size}}"], timeout: 20), c.status == 0 {
            let lines = c.stdout.split(separator: "\n")
            u.stoppedContainerCount = lines.count
            // "12.3MB (virtual 1.2GB)": the first figure is the container's own writable layer.
            u.stoppedContainers = lines.reduce(0) { $0 + parseSize(String($1.split(separator: " ").first ?? "")) }
        }
        return u
    }

    static func parseSystemDF(_ out: String) -> Usage {
        var u = Usage()
        for line in out.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = obj["Type"] as? String, let rec = obj["Reclaimable"] as? String else { continue }
            let bytes = parseSize(String(rec.split(separator: " ").first ?? ""))
            switch type {
            case "Images": u.imagesReclaimable = bytes
            case "Build Cache": u.buildCacheReclaimable = bytes
            default: break
            }
        }
        return u
    }

    /// Parses docker's human sizes: "1.2GB", "512MB", "3.4kB", "0B".
    public static func parseSize(_ s: String) -> Int64 {
        let t = s.trimmingCharacters(in: .whitespaces)
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (u, m) in units where t.hasSuffix(u) {
            return Int64((Double(t.dropLast(u.count)) ?? 0) * m)
        }
        return 0
    }

    /// Adds one virtual child per reclaimable type under each Docker data node.
    public static func enrich(_ root: FileNode, usage: Usage?) {
        guard let usage else { return }
        var dockerNodes: [FileNode] = []
        root.walk { n in
            if n.classification?.kind == .docker && n.isDirectory { dockerNodes.append(n); return false }
            return true
        }
        guard let node = dockerNodes.first(where: { $0.path.contains("com.docker.docker") }) ?? dockerNodes.first else { return }
        let unusedTagged = max(0, usage.imagesReclaimable - usage.danglingImages)
        let items: [(String, String, Int64, CostLabel, [String], String)] = [
            ("build-cache", "Build cache", usage.buildCacheReclaimable, .free, ["docker", "builder", "prune", "--all", "--force"],
             "BuildKit cache. Builds are slower the first time after removal."),
            ("dangling-images", "Dangling images", usage.danglingImages, .free, ["docker", "image", "prune", "--force"],
             "Untagged image layers left behind by rebuilds. Nothing refers to them."),
            ("unused-images", "Unused images", unusedTagged, .redownload, ["docker", "image", "prune", "--all", "--force"],
             "Tagged images no container uses. Pulled or built again when needed."),
            ("stopped-containers", "Stopped containers (\(usage.stoppedContainerCount))", usage.stoppedContainers, .loss,
             ["docker", "container", "prune", "--force"],
             "Exited containers. Anything written inside them, outside volumes, is lost."),
        ]
        for (id, label, bytes, cost, cmd, why) in items where bytes > 0 {
            let v = FileNode(id: -1, name: "#" + id, isDirectory: false, parent: node)
            v.isVirtual = true
            v.size = bytes
            v.classification = Classification(kind: .docker, cost: cost, owner: label, explanation: why,
                                              restore: cost == .loss ? nil : "docker pull / docker build",
                                              action: .command(executable: "/usr/bin/env", arguments: cmd, workingDirectory: nil),
                                              ruleID: "docker-" + id)
            node.children.append(v)
        }
    }
}
