import AppKit
import DiskwiseCore
import SwiftUI

/// Lists every selected item with its safety checks. Only a confirmed review sheet deletes anything.
struct ReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    enum Phase: Equatable { case checking, ready, countdown(Int), cleaning, finished }

    @State private var phase: Phase = .checking
    @State private var reviews: [ReviewItem] = []
    @State private var included: Set<String> = []
    @State private var dryRun = false
    @State private var typed = ""
    @State private var records: [CleanupRecord] = []
    @State private var countdownTask: Task<Void, Never>?

    private var chosen: [ReviewItem] { reviews.filter { included.contains($0.path) && !$0.isBlocked } }
    private var needsTypedConfirm: Bool { chosen.contains { $0.effectiveCost == .loss } }
    private var expected: Int64 { chosen.reduce(0) { $0 + $1.reclaimable } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16)
            Divider()
            content
            Divider()
            footer.padding(16)
        }
        .frame(minWidth: 720, idealWidth: 820, minHeight: 480, idealHeight: 600)
        .task { await runChecks() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(phase == .finished ? "Cleanup finished" : "Review cleanup").font(.title2.bold())
            switch phase {
            case .checking: Text("Running safety checks…").foregroundStyle(.secondary)
            case .finished:
                let freed = records.reduce(Int64(0)) { $0 + $1.bytesFreed }
                Text("\(records.filter(\.succeeded).count) of \(records.count) items done, \(freed.byteString) \(dryRun ? "would be " : "")freed. Logged to the cleanup history.")
                    .foregroundStyle(.secondary)
            default:
                Text("\(chosen.count) items, about \(expected.byteString) freed. Recently used items and anything that failed a check start unticked.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if phase == .checking {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if phase == .finished {
            List(records, id: \.path) { r in
                HStack {
                    Image(systemName: r.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(r.succeeded ? .green : .red)
                    VStack(alignment: .leading) {
                        Text((r.path as NSString).abbreviatingWithTildeInPath)
                        Text(r.message ?? r.action).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Text(r.bytesFreed.byteString).monospacedDigit()
                }
            }
        } else {
            List {
                ForEach(CostLabel.allCases.reversed(), id: \.self) { cost in
                    let group = reviews.filter { $0.effectiveCost == cost }
                    if !group.isEmpty {
                        Section {
                            ForEach(group) { item in reviewRow(item) }
                        } header: {
                            HStack { CostBadge(cost: cost); Text(cost.meaning) }
                        }
                    }
                }
            }
        }
    }

    private func reviewRow(_ item: ReviewItem) -> some View {
        HStack(alignment: .top) {
            Toggle("", isOn: Binding(get: { included.contains(item.path) },
                                     set: { if $0 { included.insert(item.path) } else { included.remove(item.path) } }))
                .toggleStyle(.checkbox).labelsHidden().disabled(item.isBlocked)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text((item.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if item.reclaimable < item.size * 9 / 10 {
                        Text("\(item.reclaimable.byteString) of \(item.size.byteString)").monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Text(item.size.byteString).monospacedDigit()
                    }
                }
                Text(item.classification.action.summary).font(.caption.monospaced()).foregroundStyle(.secondary)
                ForEach(item.checks, id: \.self) { check in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: icon(check.severity)).foregroundStyle(tint(check.severity))
                        Text("\(check.check): \(check.detail)").font(.caption)
                        if check.check == "App running" {
                            Button("Quit") { quitApp(named: check.detail) }.controlSize(.mini)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var footer: some View {
        HStack {
            if case .finished = phase {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Toggle("Dry run", isOn: $dryRun).help("List exactly what would happen, without removing anything")
                if needsTypedConfirm && !dryRun {
                    TextField("Type “delete” to confirm Loss items", text: $typed)
                        .textFieldStyle(.roundedBorder).frame(width: 240)
                }
                Spacer()
                Button("Cancel") { countdownTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                switch phase {
                case let .countdown(n):
                    Button("Stop (\(n))") { countdownTask?.cancel(); phase = .ready }
                        .keyboardShortcut(.defaultAction)
                case .cleaning:
                    ProgressView().controlSize(.small)
                default:
                    Button(dryRun ? "Run dry run" : "Clean up \(expected.byteString)") { start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(chosen.isEmpty || phase != .ready || (needsTypedConfirm && !dryRun && typed.lowercased() != "delete"))
                }
            }
        }
    }

    private func icon(_ s: CheckSeverity) -> String {
        switch s { case .pass: "checkmark.circle"; case .info: "info.circle"; case .warn: "exclamationmark.triangle"; case .block: "xmark.octagon" }
    }

    private func tint(_ s: CheckSeverity) -> Color {
        switch s { case .pass: .green; case .info: .secondary; case .warn: .orange; case .block: .red }
    }

    private func runChecks() async {
        let nodes = model.selectedNodes
        // Drop children whose ancestor is also selected.
        let ids = Set(nodes.map(\.id))
        let roots = nodes.filter { n in !n.ancestors.contains { ids.contains($0.id) } }
        let results = await Task.detached(priority: .userInitiated) {
            let checker = SafetyChecker()
            return roots.map { checker.review($0) }
        }.value
        reviews = results.sorted { $0.size > $1.size }
        included = Set(results.filter { r in
            !r.isBlocked && !r.checks.contains { $0.check == "Recently used" }
        }.map(\.path))
        phase = .ready
    }

    private func start() {
        // A short cancel window before anything permanent happens (DaisyDisk-style).
        guard !dryRun else { clean(); return }
        countdownTask = Task {
            for n in stride(from: 5, to: 0, by: -1) {
                phase = .countdown(n)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            clean()
        }
    }

    private func clean() {
        phase = .cleaning
        let items = chosen
        let dry = dryRun
        Task {
            let out = await Task.detached(priority: .userInitiated) { () -> [CleanupRecord] in
                let cleaner = Cleaner()
                return cleaner.execute(cleaner.plan(items), reviews: items, dryRun: dry)
            }.value
            records = out
            if !dry {
                model.applyCleanup(removedPaths: Set(out.filter(\.succeeded).map(\.path)))
                await Stats.send(Stats.cleanEvents(out, reviews: items), appVersion: AppInfo.version, endpoint: AppInfo.statsURL)
            }
            phase = .finished
        }
    }

    private func quitApp(named detail: String) {
        // detail reads "Quit <App> first."
        let name = detail.replacingOccurrences(of: "Quit ", with: "").replacingOccurrences(of: " first.", with: "")
        for app in NSWorkspace.shared.runningApplications where app.localizedName == name {
            app.terminate()
        }
    }
}
