import DiskwiseCore
import SwiftUI

@main
struct DiskwiseApp: App {
    @State private var model = AppModel()
    @StateObject private var updater = Updater()

    var body: some Scene {
        Window("Diskwise", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck)
            }
            CommandGroup(after: .newItem) {
                Button("Scan Folder…") { model.chooseFolderAndScan() }.keyboardShortcut("o")
                Button("Rescan") { model.scan() }.keyboardShortcut("r").disabled(model.result == nil)
            }
            CommandGroup(after: .toolbar) {
                ForEach(Array(ViewMode.allCases.enumerated()), id: \.element) { i, m in
                    Button(m.rawValue) { model.mode = m }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
                }
            }
        }
        Settings {
            SettingsView().environmentObject(updater)
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            switch model.state {
            case .idle where model.result == nil:
                WelcomeView()
            case let .scanning(files, bytes, path):
                ScanningView(files: files, bytes: bytes, path: path)
            case let .failed(message):
                ContentUnavailableView("Scan failed", systemImage: "exclamationmark.triangle", description: Text(message))
            default:
                if let folder = model.current {
                    BreadcrumbBar(folder: folder)
                    Divider()
                    mainView(folder)
                    Divider()
                    SelectionBar()
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("Scan", systemImage: "arrow.clockwise") { model.scan() }
                    .help("Rescan \((model.scanRoot as NSString).abbreviatingWithTildeInPath)")
                Button("Choose Folder", systemImage: "folder") { model.chooseFolderAndScan() }
            }
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $model.mode) {
                    ForEach(ViewMode.allCases) { m in Label(m.rawValue, systemImage: m.symbol).tag(m) }
                }
                .pickerStyle(.segmented)
                .disabled(model.result == nil)
            }
            ToolbarItem {
                Menu("Pick", systemImage: "checklist") {
                    Button("Everything Free (untouched 7 days)") { model.pick(maxCost: .free) }
                    Button("Free and Rebuild (untouched 7 days)") { model.pick(maxCost: .rebuild) }
                    Button("node_modules untouched for 60 days") { model.pick(kind: .buildOutput, olderThanDays: 60) }
                    Divider()
                    Button("Clear selection") { model.selection = [] }
                }
                .disabled(model.result == nil)
            }
            ToolbarItem {
                Button("Inspector", systemImage: "sidebar.right") { model.showInspector.toggle() }
            }
        }
        .inspector(isPresented: $model.showInspector) {
            InspectorView().inspectorColumnWidth(min: 260, ideal: 320, max: 460)
        }
        .sheet(isPresented: $model.showReview) { ReviewSheet().environment(model) }
        .navigationTitle("Diskwise")
        .navigationSubtitle(subtitle)
        .onChange(of: model.state) { _, state in
            guard state == .done, let path = Snapshot.path else { return }
            if let first = model.candidates.first(where: { $0.classification?.kind == .buildOutput }) { model.focused = first }
            Task {
                try? await Task.sleep(for: .seconds(2))
                Snapshot.capture(to: path)
                if UserDefaults.standard.bool(forKey: "snapshotReview") {
                    model.pick(maxCost: .rebuild)
                    model.showReview = true
                    try? await Task.sleep(for: .seconds(25))
                    if let sheet = NSApp.windows.first(where: { $0.isSheet }), let v = sheet.contentView?.superview,
                       let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-review.png")))
                    }
                }
            }
        }
    }

    private var subtitle: String {
        guard let r = model.result else { return "" }
        var s = "\((model.scanRoot as NSString).abbreviatingWithTildeInPath): \(r.root.size.byteString)"
        if let v = model.volume { s += " · \(v.available.byteString) free of \(v.total.byteString)" }
        return s
    }

    @ViewBuilder private func mainView(_ folder: FileNode) -> some View {
        switch model.mode {
        case .treemap: TreemapView(folder: folder).padding(6)
        case .ranked: RankedListView()
        case .byCost: ByCostView()
        case .tree: FolderTreeView(folder: folder)
        }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "internaldrive").font(.system(size: 56)).foregroundStyle(.tint)
            Text("See what fills your disk, and what deleting it costs").font(.title2.bold())
            Text("Diskwise scans a folder once, tags build output, caches, worktrees and app data, and checks every item before anything is removed. Nothing leaves this Mac.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 520)
            if !model.hasFullDiskAccess {
                GroupBox {
                    HStack(alignment: .top) {
                        Image(systemName: "lock.shield").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Full Disk Access is off").bold()
                            Text("Without it, folders like Mail, Safari and other apps' containers can't be measured. macOS doesn't list apps here by itself: click + in Full Disk Access, choose Diskwise (or drag it in from Finder), switch it on, then reopen Diskwise.")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Button("Open Full Disk Access") { FullDiskAccess.openSettings() }
                                Button("Show Diskwise in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                                }
                            }
                            if !Bundle.main.bundlePath.hasPrefix("/Applications/") {
                                Text("Move Diskwise to Applications first; the permission is tied to this copy.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .frame(maxWidth: 520)
            }
            HStack {
                Button("Scan Home Folder") { model.scanRoot = NSHomeDirectory(); model.scan() }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Button("Choose Folder…") { model.chooseFolderAndScan() }.controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.hasFullDiskAccess = FullDiskAccess.isGranted
        }
    }
}

struct ScanningView: View {
    @Environment(AppModel.self) private var model
    let files: Int
    let bytes: Int64
    let path: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text("\(files.formatted()) files · \(bytes.byteString)").font(.title3.monospacedDigit())
            Text((path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 520)
            Button("Cancel") { model.cancelScan() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BreadcrumbBar: View {
    @Environment(AppModel.self) private var model
    let folder: FileNode

    var body: some View {
        HStack(spacing: 4) {
            Button("Up", systemImage: "chevron.up") { if let p = folder.parent { model.current = p } }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(folder.parent == nil)
            ForEach(folder.ancestors + [folder]) { n in
                if n.id != (folder.ancestors.first ?? folder).id { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                Button(n.displayName) { model.current = n }.buttonStyle(.borderless)
                    .fontWeight(n.id == folder.id ? .semibold : .regular)
            }
            Spacer()
            if let saved = model.loadedFromIndex {
                Label("Saved scan, \(saved.formatted(.relative(presentation: .named)))", systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.orange)
                    .help("Shown from the last scan without touching the disk. Items are re-checked before anything is removed.")
                Button("Rescan") { model.scan() }.controlSize(.small)
            }
            if let v = model.volume, v.purgeable > 0 {
                Text("\(v.purgeable.byteString) purgeable").font(.caption).foregroundStyle(.secondary)
                    .help("Space macOS frees on its own when needed (caches, local snapshots)")
            }
            Text(folder.size.byteString).monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

struct SelectionBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack {
            if model.selection.isEmpty {
                Text("Tick items in any view, or use Pick in the toolbar.").foregroundStyle(.secondary)
            } else {
                Text("\(model.selection.count) selected · \(model.selectedBytes.byteString)").monospacedDigit()
                if let worst = model.worstSelectedCost {
                    Text("Worst cost:").foregroundStyle(.secondary)
                    CostBadge(cost: worst)
                }
            }
            Spacer()
            Button("Clear") { model.selection = [] }.disabled(model.selection.isEmpty)
            Button("Review…") { model.showReview = true }
                .buttonStyle(.borderedProminent)
                .disabled(model.selection.isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }
}
