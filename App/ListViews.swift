import DiskwiseCore
import SwiftUI

/// Small coloured cost badge used in every view.
struct CostBadge: View {
    let cost: CostLabel
    var body: some View {
        Text(cost.title)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(cost.color.opacity(0.18), in: Capsule())
            .foregroundStyle(cost.color)
    }
}

struct CheckToggle: View {
    @Environment(AppModel.self) private var model
    let node: FileNode
    var body: some View {
        let protected = node.effectiveClassification?.kind == .protected
        Toggle("", isOn: Binding(
            get: { model.selection.contains(node.id) },
            set: { on in if on { model.selection.insert(node.id) } else { model.selection.remove(node.id) } }))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(protected)
            .help(protected ? "Protected; never offered for cleanup" : "Add to selection")
    }
}

@MainActor private let relative: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .short
    return f
}()

@MainActor func lastUsedString(_ d: Date?) -> String {
    guard let d else { return "–" }
    return relative.localizedString(for: d, relativeTo: Date())
}

// MARK: - Largest items

/// Every classified item, largest first. This is where bulk selection happens.
struct RankedListView: View {
    @Environment(AppModel.self) private var model
    @State private var sort = [KeyPathComparator(\FileNode.size, order: .reverse)]
    @State private var rowSelection: Set<FileNode.ID> = []
    @State private var filter = ""

    var rows: [FileNode] {
        let base = filter.isEmpty ? model.candidates : model.candidates.filter {
            $0.path.localizedCaseInsensitiveContains(filter)
                || ($0.classification?.kind.rawValue.localizedCaseInsensitiveContains(filter) ?? false)
        }
        return base.sorted(using: sort)
    }

    var body: some View {
        Table(rows, selection: $rowSelection, sortOrder: $sort) {
            TableColumn("") { n in CheckToggle(node: n) }.width(22)
            TableColumn("Name", value: \.name) { n in
                VStack(alignment: .leading, spacing: 1) {
                    Text(n.isVirtual ? "Docker / \(n.displayName)" : (n.classification?.owner.map { "\($0) / \(n.name)" } ?? n.name))
                    Text(((n.isVirtual ? n.parent?.path ?? "" : n.path) as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            TableColumn("Size", value: \.size) { n in Text(n.size.byteString).monospacedDigit() }.width(80)
            TableColumn("Kind") { n in Text(n.classification?.kind.rawValue ?? "") }.width(110)
            TableColumn("Cost") { n in if let c = n.classification { CostBadge(cost: c.cost) } }.width(90)
            TableColumn("Last changed") { n in Text(lastUsedString(n.modified)).foregroundStyle(.secondary) }.width(100)
        }
        .searchable(text: $filter, placement: .toolbar, prompt: "Filter items")
        .onChange(of: rowSelection) { _, ids in
            if let id = ids.first, let n = model.node(id) { model.focused = n }
        }
        .contextMenu(forSelectionType: FileNode.ID.self) { ids in
            Button("Tick") { model.selection.formUnion(ids) }
            Button("Untick") { model.selection.subtract(ids) }
            Divider()
            if let id = ids.first, let n = model.node(id) {
                Button("Reveal in Finder") { model.reveal(n) }.disabled(n.isVirtual)
                Divider()
                Button("Never Show This") { model.neverShow(n) }.disabled(n.isVirtual)
            }
        } primaryAction: { ids in
            if let id = ids.first, let n = model.node(id) { model.reveal(n) }
        }
    }
}

// MARK: - Grouped by cost

/// Same candidates grouped from cheapest to most expensive: the safe starting point for a first cleanup.
struct ByCostView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(selection: Binding(get: { model.focused?.id }, set: { id in model.focused = id.flatMap(model.node) })) {
            ForEach(CostLabel.allCases, id: \.self) { cost in
                let items = model.candidates.filter { $0.classification?.cost == cost && $0.classification?.kind != .protected }
                if !items.isEmpty {
                    Section {
                        ForEach(items.prefix(200)) { n in
                            HStack {
                                CheckToggle(node: n)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(n.classification?.owner.map { "\($0) / \(n.name)" } ?? n.name)
                                    Text(n.classification?.explanation ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(lastUsedString(n.modified)).font(.caption).foregroundStyle(.secondary)
                                Text(n.size.byteString).monospacedDigit().frame(width: 80, alignment: .trailing)
                            }
                            .tag(n.id)
                        }
                    } header: {
                        HStack {
                            CostBadge(cost: cost)
                            Text(cost.meaning).foregroundStyle(.secondary)
                            Spacer()
                            Text(items.reduce(Int64(0)) { $0 + $1.size }.byteString).monospacedDigit()
                            Button("Tick all") { model.pick(maxCost: cost) }
                                .buttonStyle(.link)
                                .disabled(cost == .loss)
                                .help("Ticks every \(cost.title) item untouched for 7 days (and cheaper ones)")
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Finder-style tree

/// Finder's list layout plus the columns Finder lacks: file count, hidden size, owner.
struct FolderTreeView: View {
    @Environment(AppModel.self) private var model
    let folder: FileNode
    @State private var rowSelection: Set<FileNode.ID> = []

    var body: some View {
        Table(folder.children, children: \.optionalChildren, selection: $rowSelection) {
            TableColumn("Name") { n in
                HStack(spacing: 6) {
                    CheckToggle(node: n)
                    Image(systemName: n.isDirectory ? "folder.fill" : "doc")
                        .foregroundStyle(n.isHidden ? .secondary : Color.accentColor)
                    Text(n.name).foregroundStyle(n.isHidden ? .secondary : .primary)
                }
            }
            TableColumn("Size") { n in Text(n.size.byteString).monospacedDigit() }.width(80)
            TableColumn("Files") { n in Text(n.fileCount.formatted()).monospacedDigit().foregroundStyle(.secondary) }.width(80)
            TableColumn("Hidden") { n in Text(n.hiddenBytes > 0 ? n.hiddenBytes.byteString : "–").monospacedDigit().foregroundStyle(.secondary) }.width(80)
            TableColumn("Owner") { n in Text(n.effectiveClassification?.owner ?? "") }.width(110)
            TableColumn("Cost") { n in if let c = n.classification { CostBadge(cost: c.cost) } }.width(90)
            TableColumn("Modified") { n in Text(lastUsedString(n.modified)).foregroundStyle(.secondary) }.width(90)
        }
        .onChange(of: rowSelection) { _, ids in
            if let id = ids.first, let n = model.node(id) { model.focused = n }
        }
        .contextMenu(forSelectionType: FileNode.ID.self) { ids in
            Button("Tick") { model.selection.formUnion(ids) }
            Button("Untick") { model.selection.subtract(ids) }
            if let id = ids.first, let n = model.node(id) {
                Divider()
                Button("Never Show This") { model.neverShow(n) }.disabled(n.isVirtual)
            }
        } primaryAction: { ids in
            if let id = ids.first, let n = model.node(id) { model.drill(into: n) }
        }
    }
}
