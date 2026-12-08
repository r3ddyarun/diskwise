import DiskwiseCore
import Sparkle
import SwiftUI

/// Wraps Sparkle's standard updater. Feed URL and public key come from Info.plist.
@MainActor
final class Updater: ObservableObject {
    let controller: SPUStandardUpdaterController
    @Published var canCheck = false

    init() {
        // Without a public key (local dev builds) Sparkle would refuse to run; don't start it.
        let hasKey = !(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").isEmpty
        controller = SPUStandardUpdaterController(startingUpdater: hasKey, updaterDelegate: nil, userDriverDelegate: nil)
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() { controller.checkForUpdates(nil) }

    var automatic: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }
}

enum AppInfo {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0" }
    static var statsURL: URL? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: "DWStatsURL") as? String, s.hasPrefix("https://") else { return nil }
        return URL(string: s)
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            ExclusionSettings().tabItem { Label("Exclusions", systemImage: "eye.slash") }
            PrivacySettings().tabItem { Label("Privacy", systemImage: "hand.raised") }
        }
        .frame(width: 560, height: 420)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var updater: Updater
    @AppStorage("rulesFeedEnabled") private var feedEnabled = true
    @State private var feedStatus = ""
    @State private var checking = false

    var body: some View {
        Form {
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: Binding(get: { updater.automatic }, set: { updater.automatic = $0 }))
                Button("Check Now") { updater.check() }.disabled(!updater.canCheck)
            }
            Section {
                Toggle("Get new classifier rules between releases", isOn: $feedEnabled)
                HStack {
                    Button(checking ? "Checking…" : "Update Rules Now") {
                        checking = true
                        Task {
                            let r = await RulesFeed().update()
                            feedStatus = switch r {
                            case let .updated(v): "Installed rules version \(v). Rescan to apply."
                            case let .unchanged(v): "Up to date (version \(v))."
                            case let .rejected(why): why
                            case let .failed(why): "Couldn't check: \(why)"
                            case .disabled: "Rule updates are off."
                            }
                            checking = false
                        }
                    }
                    .disabled(!feedEnabled || checking)
                    Text(feedStatus).font(.caption).foregroundStyle(.secondary)
                }
                Text("Rules: version \(LoadedRules.current().set.version) (\(LoadedRules.current().origin.rawValue)).")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Classifier rules")
            } footer: {
                Text("Rule files are signed; an unsigned or tampered file is ignored. Protected folders, your home folder's top level and Documents, Desktop, Pictures, Movies and Music are off-limits to downloaded rules, and downloaded rules can only move items to the Trash.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct ExclusionSettings: View {
    @State private var list = Exclusions.list
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Folders here are never scanned or offered for cleanup. Changes apply to the next scan.")
                .font(.callout).foregroundStyle(.secondary)
            List(list, id: \.self, selection: $selection) { Text($0).font(.system(.body, design: .monospaced)) }
                .listStyle(.bordered)
            HStack {
                Button("Add Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = true
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { panel.urls.forEach { Exclusions.add($0.path) }; list = Exclusions.list }
                }
                Button("Remove") { if let s = selection { Exclusions.remove(s); list = Exclusions.list } }
                    .disabled(selection == nil)
                Spacer()
                Button("Restore Defaults") { Exclusions.list = Exclusions.defaults; list = Exclusions.list }
            }
        }
        .padding()
    }
}

private struct PrivacySettings: View {
    @AppStorage(Stats.enabledKey) private var statsEnabled = false

    private var preview: String {
        let sample = Stats.payload([
            Stats.Event(name: "scan", files: "1M-10M", bytes: "100GB-1TB", seconds: "30-60"),
            Stats.Event(name: "clean", kind: "Build output", cost: "Rebuild", rule: "node-modules", items: 3, freed: "1-10GB"),
        ], appVersion: AppInfo.version)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: (try? enc.encode(sample)) ?? Data(), as: UTF8.self)
    }

    var body: some View {
        Form {
            Section {
                Text("Scans, paths, file names and assistant questions never leave this Mac.")
                Toggle("Share anonymous usage stats", isOn: $statsEnabled)
                    .disabled(AppInfo.statsURL == nil)
                if AppInfo.statsURL == nil {
                    Text("Not configured in this build.").font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Off unless you turn it on. Sent after a scan or cleanup: size buckets, item kinds, cost labels and rule ids. The server keeps daily totals only and no IP addresses.")
            }
            Section("Exactly what is sent (example)") {
                ScrollView {
                    Text(preview).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 150)
            }
        }
        .formStyle(.grouped)
    }
}
