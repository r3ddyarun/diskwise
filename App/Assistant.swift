#if canImport(FoundationModels)
import FoundationModels
import DiskwiseCore
import Observation
import SwiftUI

/// A Sendable snapshot of the scan index the model's tools read from.
struct IndexSnapshot: Sendable {
    struct Item: Sendable {
        let path: String
        let size: Int64
        let kind: String
        let cost: String
        let owner: String?
        let explanation: String
        let restore: String?
        let modified: Date?
    }
    let items: [Item]
    let scannedRoot: String
    let total: Int64

    @MainActor init(model: AppModel) {
        items = model.candidates.compactMap { n in
            guard let c = n.classification else { return nil }
            return Item(path: n.path, size: n.size, kind: c.kind.rawValue, cost: c.cost.title, owner: c.owner,
                        explanation: c.explanation, restore: c.restore, modified: n.modified)
        }
        scannedRoot = model.scanRoot
        total = model.root?.size ?? 0
    }

    func line(_ i: Item) -> String {
        let days = i.modified.map { Int(Date().timeIntervalSince($0) / 86_400) }
        let tilde = (i.path as NSString).abbreviatingWithTildeInPath
        return "\(tilde) | \(i.size.byteString) | \(i.kind) | cost \(i.cost)\(i.owner.map { " | owner \($0)" } ?? "")\(days.map { " | changed \($0)d ago" } ?? "")"
    }
}

@available(macOS 26.0, *)
struct SearchIndexTool: Tool {
    let name = "searchIndex"
    let description = "Search scanned cleanup candidates. Returns up to 20 matches, largest first, with size, kind, cost label, owner and days since last change, plus totals."
    let snapshot: IndexSnapshot

    @Generable
    struct Arguments {
        @Guide(description: "Text to match in the path or owner, e.g. 'node_modules' or 'Cursor'. Empty for all.")
        var query: String
        @Guide(description: "Kind filter, one of: Build output, Package cache, Git worktree, Docker data, Xcode, App cache, App data, Cloud-synced, Toolchain, AI models, Logs. Empty for any.")
        var kind: String
        @Guide(description: "Cost filter: Free, Rebuild, Re-download or Loss. Empty for any.")
        var cost: String
        @Guide(description: "Only items not changed for at least this many days. 0 for no limit.")
        var olderThanDays: Int
        @Guide(description: "Minimum size in megabytes. 0 for no limit.")
        var minSizeMB: Int
    }

    func call(arguments a: Arguments) async throws -> String {
        let cutoff = Date().addingTimeInterval(-Double(a.olderThanDays) * 86_400)
        let matches = snapshot.items.filter { i in
            (a.query.isEmpty || i.path.localizedCaseInsensitiveContains(a.query) || (i.owner?.localizedCaseInsensitiveContains(a.query) ?? false))
                && (a.kind.isEmpty || i.kind.caseInsensitiveCompare(a.kind) == .orderedSame)
                && (a.cost.isEmpty || i.cost.caseInsensitiveCompare(a.cost) == .orderedSame)
                && (a.olderThanDays <= 0 || (i.modified ?? .distantPast) < cutoff)
                && i.size >= Int64(a.minSizeMB) * 1_000_000
        }
        let total = matches.reduce(Int64(0)) { $0 + $1.size }
        let lines = matches.prefix(20).map(snapshot.line).joined(separator: "\n")
        return "\(matches.count) matches, \(total.byteString) total.\n\(lines)"
    }
}

@available(macOS 26.0, *)
struct DescribeItemTool: Tool {
    let name = "describeItem"
    let description = "Explain one scanned item: what it is, its cost label, how to restore it. Use a path from searchIndex."
    let snapshot: IndexSnapshot

    @Generable
    struct Arguments {
        @Guide(description: "Path or folder name of the item, e.g. '~/Library/Developer/Xcode/DerivedData' or 'vm_bundles'.")
        var path: String
    }

    func call(arguments a: Arguments) async throws -> String {
        let q = (a.path as NSString).expandingTildeInPath
        guard let i = snapshot.items.first(where: { $0.path == q }) ?? snapshot.items.first(where: { $0.path.hasSuffix("/" + a.path) || $0.path.localizedCaseInsensitiveContains(a.path) }) else {
            return "No classified item matches '\(a.path)'. Answer from general knowledge and say it's a guess."
        }
        return "\(snapshot.line(i))\nWhat it is: \(i.explanation)\nRestore: \(i.restore ?? "not regenerable")"
    }
}

@available(macOS 26.0, *)
struct ProposeSelectionTool: Tool {
    let name = "proposeSelection"
    let description = "Tick items in the app and open the review sheet so the user can confirm. Never deletes anything."
    let snapshot: IndexSnapshot
    let apply: @Sendable ([String]) async -> Void

    @Generable
    struct Arguments {
        @Guide(description: "Paths exactly as returned by searchIndex (tilde form is fine).")
        var paths: [String]
    }

    func call(arguments a: Arguments) async throws -> String {
        let full = a.paths.map { ($0 as NSString).expandingTildeInPath }
        let known = Set(snapshot.items.map(\.path))
        let valid = full.filter { known.contains($0) }
        await apply(valid)
        return "Opened the review sheet with \(valid.count) item(s). The user confirms there."
    }
}

@available(macOS 26.0, *)
@Observable
@MainActor
final class Assistant {
    struct Message: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
    }

    var messages: [Message] = []
    var busy = false
    private var session: LanguageModelSession?

    static var availability: SystemLanguageModel.Availability { SystemLanguageModel.default.availability }
    static var isAvailable: Bool {
        if case .available = availability { return true }
        return false
    }

    static var unavailableReason: String {
        switch availability {
        case .available: return ""
        case .unavailable(.deviceNotEligible): return "This Mac doesn't support Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings to ask questions."
        case .unavailable(.modelNotReady): return "The on-device model is still downloading."
        case .unavailable: return "The on-device model isn't available."
        }
    }

    func reset() { session = nil; messages = [] }

    func send(_ text: String, model: AppModel) async {
        messages.append(.init(fromUser: true, text: text))
        busy = true
        defer { busy = false }
        if session == nil {
            let snap = IndexSnapshot(model: model)
            let apply: @Sendable ([String]) async -> Void = { paths in
                await MainActor.run {
                    model.select(paths: paths)
                    model.showReview = true
                }
            }
            session = LanguageModelSession(
                tools: [SearchIndexTool(snapshot: snap), DescribeItemTool(snapshot: snap),
                        ProposeSelectionTool(snapshot: snap, apply: apply)],
                instructions: """
                You help a developer free disk space on their Mac. The scan covered \((snap.scannedRoot as NSString).abbreviatingWithTildeInPath), \(snap.total.byteString) in total.
                Use searchIndex to find items and describeItem to explain them; don't invent paths or sizes.
                Cost labels: Free regenerates by itself; Rebuild needs a command; Re-download comes from the network; Loss can't be recovered.
                Only proposeSelection when the user asks you to pick or clean things. You never delete; the review sheet does.
                Answer in two to four short sentences.
                """)
        }
        do {
            let response = try await session!.respond(to: text)
            messages.append(.init(fromUser: false, text: response.content))
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
            session = nil
            messages.append(.init(fromUser: false, text: "That conversation got too long for the on-device model. I've started a fresh one; ask again."))
        } catch {
            messages.append(.init(fromUser: false, text: "Couldn't answer: \(error.localizedDescription)"))
        }
    }
}

@available(macOS 26.0, *)
struct AssistantView: View {
    @Environment(AppModel.self) private var model
    @State private var assistant = Assistant()
    @State private var draft = ""

    private let suggestions = [
        "What's using the most space?",
        "Which repos haven't I touched in three months?",
        "Pick every cache I can get back for free",
        "Is it safe to delete vm_bundles?",
    ]

    var body: some View {
        VStack(spacing: 0) {
            if !Assistant.isAvailable {
                ContentUnavailableView("Assistant unavailable", systemImage: "apple.intelligence",
                                       description: Text(Assistant.unavailableReason + " Everything else works without it."))
            } else if model.result == nil {
                ContentUnavailableView("Scan first", systemImage: "magnifyingglass", description: Text("The assistant answers questions about a scan."))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if assistant.messages.isEmpty {
                                Text("Runs on this Mac. No path or question leaves it.").font(.caption).foregroundStyle(.secondary)
                                ForEach(suggestions, id: \.self) { s in
                                    Button(s) { ask(s) }.buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                            ForEach(assistant.messages) { m in
                                Text(m.text)
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: m.fromUser ? .trailing : .leading)
                                    .background(m.fromUser ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.1),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .id(m.id)
                            }
                            if assistant.busy { ProgressView().controlSize(.small) }
                        }
                        .padding(10)
                    }
                    .onChange(of: assistant.messages.count) { _, _ in
                        if let last = assistant.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                Divider()
                HStack {
                    TextField("Ask about this scan", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { ask(draft) }
                    Button("New", systemImage: "arrow.counterclockwise") { assistant.reset() }
                        .labelStyle(.iconOnly).help("Start a new conversation")
                }
                .padding(8)
            }
        }
        .onChange(of: model.result?.finishedAt) { _, _ in assistant.reset() }
    }

    private func ask(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !assistant.busy else { return }
        draft = ""
        Task { await assistant.send(t, model: model) }
    }
}
#endif
