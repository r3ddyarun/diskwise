import DiskwiseCore
import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            if AssistantSupport.isAvailable {
                Picker("", selection: $tab) {
                    Text("Info").tag(0)
                    Text("Ask").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                Divider()
            }
            if tab == 0 || !AssistantSupport.isAvailable {
                ItemInfoView()
            } else if #available(macOS 26.0, *) {
                AssistantView()
            }
        }
    }
}

struct ItemInfoView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let n = model.focused {
            let c = n.effectiveClassification
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: n.isDirectory ? "folder.fill" : "doc.fill").foregroundStyle(n.tint)
                        Text(n.displayName).font(.title3.bold()).lineLimit(2)
                    }
                    Text(n.isVirtual ? "Inside " + ((n.parent?.path ?? "") as NSString).abbreviatingWithTildeInPath : (n.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)

                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        row("Size", n.size.byteString)
                        if n.sharedBytes > 0 { row("Shared", "\(n.sharedBytes.byteString) hardlinked; deleting frees less") }
                        row("Files", n.fileCount.formatted())
                        if n.hiddenBytes > 0 { row("Hidden", n.hiddenBytes.byteString) }
                        row("Last changed", lastUsedString(n.modified))
                        if let c {
                            row("Kind", c.kind.rawValue)
                            if let o = c.owner { row("Owner", o) }
                            GridRow {
                                Text("Cost").foregroundStyle(.secondary)
                                CostBadge(cost: c.cost)
                            }
                        }
                    }

                    if let c {
                        Text(c.explanation).fixedSize(horizontal: false, vertical: true)
                        if let r = c.restore {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("How it comes back").font(.caption).foregroundStyle(.secondary)
                                Text(r).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Cleanup").font(.caption).foregroundStyle(.secondary)
                            Text(c.action.summary).font(.system(.callout, design: .monospaced))
                        }
                    } else {
                        Text("Untagged. Diskwise doesn't guess; ask the assistant or look inside.")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Button("Reveal in Finder") { model.reveal(n) }.disabled(n.isVirtual)
                        Button("Never Show") { model.neverShow(n) }.disabled(n.isVirtual)
                            .help("Add to Exclusions in Settings; skipped on the next scan")
                        if n.isDirectory && !n.children.isEmpty { Button("Open") { model.drill(into: n) } }
                    }
                    if c?.kind != .protected && c?.action != CleanAction.none {
                        Button(model.selection.contains(n.id) ? "Remove from selection" : "Add to selection") { model.toggle(n) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "cursorarrow.click",
                                   description: Text("Click any block or row to see what it is and what deleting it costs."))
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled)
        }
    }
}

/// The assistant needs macOS 26 with Apple Intelligence; elsewhere the Ask tab is hidden.
@MainActor enum AssistantSupport {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return Assistant.isAvailable }
        #endif
        return false
    }
}
