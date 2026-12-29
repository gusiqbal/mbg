import SwiftUI

private let accent = Color(red: 0.145, green: 0.388, blue: 0.922)
private let tinted = Color.primary.opacity(0.045)
private let warning = Color.orange.opacity(0.22)
private let sizeColumn: CGFloat = 84
private let refreshSeconds: UInt64 = 10   // how often the Activity tab re-reads what is running
private let stackIcons = ["port": "network", "docker": "shippingbox", "sim": "iphone", "emu": "iphone"]

func size(_ kb: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(kb) * 1024, countStyle: .file)
}

@main struct MBGApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        Window("Mac Bin Gone", id: "main") {
            ContentView().environmentObject(model).tint(accent).task { await model.start() }
        }
        .defaultSize(width: 920, height: 760)
        MenuBarExtra("Mac Bin Gone", systemImage: "trash") {
            MenuView().environmentObject(model).tint(accent)
        }
        .menuBarExtraStyle(.window)
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Model

    var body: some View {
        VStack(spacing: 0) {
            switch m.tab {
            case .clean: CleanView()
            case .large: LargeView()
            case .old: OldView()
            case .activity: ActivityView()
            }
        }
        .frame(minWidth: 620, minHeight: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Section", selection: $m.tab) {
                    ForEach(Model.Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            ToolbarItem {
                Button { Task { await m.scan() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Scan again").disabled(m.scanning || m.steps != nil)
            }
        }
        .sheet(isPresented: $m.confirming) { ConfirmSheet().environmentObject(m).tint(accent) }
    }
}

// MARK: Shared pieces

extension View {
    /// The 13pt secondary text every explanatory line uses.
    func caption() -> some View { font(.system(size: 13)).foregroundStyle(.secondary) }
}

/// The centred reading column every screen uses.
struct Page<Content: View>: View {
    var width: CGFloat = 680
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) { content }
                .frame(maxWidth: width, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 40)
                .frame(maxWidth: .infinity)
        }
    }
}

struct Heading: View {
    let title: String, subtitle: String
    var large = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: large ? 34 : 28, weight: .semibold))
            Text(subtitle).font(.system(size: 15)).foregroundStyle(.secondary)
        }
    }
}

struct Primary: ButtonStyle {
    var wide = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
            .padding(.horizontal, 22).frame(maxWidth: wide ? .infinity : nil, minHeight: 36)
            .background(Color.primary, in: RoundedRectangle(cornerRadius: 10))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.35)
    }
}

/// The selection summary and main action pinned under a list.
struct Footer: View {
    let title: String, subtitle: String, action: String, enabled: Bool, run: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                    Text(subtitle).caption()
                }
                Spacer()
                Button(action, action: run).buttonStyle(Primary()).disabled(!enabled)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
    }
}

struct StorageBar: View {
    @EnvironmentObject var m: Model
    var cleanLabel = "Can be cleaned"
    var legend = true

    var body: some View {
        let clean = m.cleanableKB, other = max(0, m.totalKB - m.freeKB - clean)
        VStack(alignment: .leading, spacing: 12) {
            GeometryReader { g in
                let unit = max(0, g.size.width - 4) / CGFloat(max(1, m.totalKB))
                HStack(spacing: 2) {
                    Rectangle().fill(.tint).frame(width: unit * CGFloat(clean))
                    Rectangle().fill(Color.primary.opacity(0.3)).frame(width: unit * CGFloat(other))
                    Rectangle().fill(Color.primary.opacity(0.1))
                }
            }
            .frame(height: 10).clipShape(Capsule())
            if legend {
                HStack(spacing: 24) {
                    key(.tint, cleanLabel, clean)
                    key(Color.primary.opacity(0.3), "Other files", other)
                    key(Color.primary.opacity(0.1), "Free", m.freeKB)
                }
                .font(.system(size: 13))
            }
        }
    }

    private func key<S: ShapeStyle>(_ style: S, _ label: String, _ kb: Int) -> some View {
        HStack(spacing: 8) {
            Circle().fill(style).frame(width: 8, height: 8)
            Text(label).foregroundStyle(.secondary)
            Text(size(kb))
        }
    }
}

// MARK: Clean up

struct CleanView: View {
    @EnvironmentObject var m: Model
    @State private var open: Set<String> = [catalog[0].id]

    var body: some View {
        if m.steps != nil { RunView() } else { chooser }
    }

    private var chooser: some View {
        let kb = m.picked.reduce(0) { $0 + m.kb($1) }
        return VStack(spacing: 0) {
            Page {
                VStack(alignment: .leading, spacing: 16) {
                    Heading(title: m.problem ?? "\(size(m.cleanableKB)) can be freed",
                            subtitle: m.scanning ? "Still measuring folders…" : "This Mac has \(size(m.freeKB)) free right now.", large: true)
                    StorageBar()
                }
                if let logs = m.oneDriveLogsKB { oneDriveNotice(logs) }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Choose what to clean").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).padding(.bottom, 4)
                    ForEach(m.groups) { group in
                        GroupCard(group: group, open: Binding(
                            get: { open.contains(group.id) },
                            set: { if $0 { open.insert(group.id) } else { open.remove(group.id) } }))
                    }
                }
            }
            Footer(title: m.picked.isEmpty ? "Nothing selected" : "\(size(kb)) selected",
                   subtitle: m.picked.isEmpty ? "Tick the things you want to remove." : "\(m.picked.count) \(m.picked.count == 1 ? "item" : "items")",
                   action: "Clean up…", enabled: !m.picked.isEmpty) { m.confirming = true }
        }
    }

    private func oneDriveNotice(_ kb: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
            Text("OneDrive logs take up \(size(kb)). If they keep growing, quit OneDrive first, then clean them.")
            Spacer()
            Button("Select") { m.selected.insert("onedrive-logs") }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(warning, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct GroupCard: View {
    @EnvironmentObject var m: Model
    let group: Group
    @Binding var open: Bool

    var body: some View {
        let rows = m.rows(in: group), ids = Set(rows.map(\.id)), picked = ids.intersection(m.selected)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Toggle(isOn: ticked(ids)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name).font(.system(size: 15, weight: .semibold))
                        Text(group.desc).caption()
                    }
                    .padding(.leading, 6)
                }
                .toggleStyle(.checkbox).disabled(rows.isEmpty)
                Spacer()
                if !picked.isEmpty && picked != ids {
                    Text("\(picked.count) of \(ids.count) selected").font(.system(size: 13)).foregroundStyle(.tint)
                }
                Text(rows.isEmpty ? "Nothing to clean" : size(rows.reduce(0) { $0 + m.kb($1) }))
                    .font(.system(size: 15)).monospacedDigit().foregroundStyle(rows.isEmpty ? .secondary : .primary)
                Button { open.toggle() } label: {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0)).frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel(open ? "Hide items in \(group.name)" : "Show items in \(group.name)")
                .opacity(rows.count > 1 ? 1 : 0).disabled(rows.count < 2)
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 12)
            if open && rows.count > 1 { items(rows) }
        }
        .background(tinted, in: RoundedRectangle(cornerRadius: 12))
    }

    private func items(_ rows: [Row]) -> some View {
        let empty = m.emptyRows(in: group).map(\.name)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                HStack(spacing: 12) {
                    Toggle(isOn: ticked([row.id])) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.name).font(.system(size: 14))
                            if !row.note.isEmpty { Text(row.note).caption() }
                        }
                        .padding(.leading, 6)
                    }
                    .toggleStyle(.checkbox)
                    Spacer()
                    if row.warn { Tag(text: "Check first") }
                    Text(size(m.kb(row))).font(.system(size: 14)).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
            }
            if !empty.isEmpty {
                Text("\(ListFormatter.localizedString(byJoining: empty)) \(empty.count == 1 ? "has" : "have") nothing to clean.")
                    .caption().padding(.leading, 38).padding(.vertical, 6)
            }
        }
        .padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .padding([.horizontal, .bottom], 6)
    }

    private func ticked(_ ids: Set<String>) -> Binding<Bool> {
        Binding(get: { !ids.isEmpty && ids.isSubset(of: m.selected) },
                set: { if $0 { m.selected.formUnion(ids) } else { m.selected.subtract(ids) } })
    }
}

struct Tag: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(warning, in: RoundedRectangle(cornerRadius: 6))
    }
}

struct ConfirmSheet: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) private var dismiss
    @State private var showCommands = false

    var body: some View {
        let rows = m.picked
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Free up \(size(rows.reduce(0) { $0 + m.kb($1) }))?").font(.system(size: 20, weight: .semibold))
                Text("\(rows.count == 1 ? "This item" : "These \(rows.count) items") will be removed.").foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.name)
                            if row.warn { Text(row.note).caption() }
                        }
                        Spacer()
                        Text(size(m.kb(row))).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 7)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(tinted, in: RoundedRectangle(cornerRadius: 10))
            DisclosureGroup("Show the commands that will run", isExpanded: $showCommands) {
                Text(rows.flatMap { m.commands(for: $0) }.joined(separator: "\n"))
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            .font(.system(size: 13))
            Text("Removed files do not go to the Trash, so this cannot be undone.").caption()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.controlSize(.large).keyboardShortcut(.cancelAction)
                Button("Clean up") { dismiss(); Task { await m.clean() } }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440)
    }
}

/// Progress while cleaning, then the result.
struct RunView: View {
    @EnvironmentObject var m: Model

    var body: some View {
        let steps = m.steps ?? []
        let freed = steps.reduce(0) { if case .done(let kb) = $1.status { return $0 + kb } else { return $0 } }
        let done = steps.filter { $0.status != .waiting && $0.status != .running }.count
        let failed = steps.filter { if case .failed = $0.status { return true } else { return false } }.count
        Page(width: 480) {
            if m.finished {
                Image(systemName: failed == 0 ? "checkmark.circle" : "exclamationmark.circle").font(.system(size: 40, weight: .light)).foregroundStyle(.tint)
                Heading(title: "\(size(freed)) freed",
                        subtitle: (failed == 0 ? "" : "\(failed) could not be removed. ") + "This Mac now has \(size(m.freeKB)) free.", large: true)
                StorageBar(cleanLabel: "Left to clean")
            } else {
                Heading(title: "Cleaning up", subtitle: "\(done) of \(steps.count) done. \(size(freed)) freed so far.")
                ProgressView(value: Double(done), total: Double(max(1, steps.count)))
            }
            VStack(spacing: 0) {
                ForEach(steps) { step in
                    StepRow(step: step)
                    if step.id != steps.last?.id { Divider() }
                }
            }
            if m.finished {
                Button("Done") { m.steps = nil }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Button(m.stopping ? "Stopping after this item" : "Stop after this item") { m.stopping = true }
                        .controlSize(.large).disabled(m.stopping)
                    Text("Items that are already removed stay removed.").caption()
                }
            }
        }
    }
}

struct StepRow: View {
    let step: Step

    var body: some View {
        HStack(spacing: 14) {
            icon.frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(step.row.name).fontWeight(step.status == .running ? .semibold : .regular)
                if case .failed(let log) = step.status {
                    Text(log.trimmingCharacters(in: .whitespacesAndNewlines)).caption().lineLimit(2)
                }
            }
            Spacer()
            Text(status).monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder private var icon: some View {
        switch step.status {
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle")
        case .failed: Image(systemName: "exclamationmark.triangle")
        case .waiting, .skipped: Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }

    private var status: String {
        switch step.status {
        case .waiting: return "Waiting"
        case .running: return "Removing now"
        case .done(let kb): return "\(size(kb)) freed"
        case .failed: return "Failed"
        case .skipped: return "Not removed"
        }
    }
}

// MARK: Large folders

struct LargeView: View {
    @EnvironmentObject var m: Model
    @State private var dir = ""
    @State private var picked: String?
    @State private var loading = false

    private var items: [Sized] { Array(m.inside(current).prefix(20)) }

    /// What is in this folder but not in the list.
    private var restKB: Int {
        let all = m.folderKB(current) ?? m.inside(current).reduce(0) { $0 + $1.kb }
        return max(0, all - items.reduce(0) { $0 + $1.kb })
    }

    private var current: String { dir.isEmpty ? m.home : dir }

    private var crumbs: [Sized] {   // kb unused; a crumb is a name for a path
        current.dropFirst(m.home.count).split(separator: "/").reduce(into: [Sized(kb: 0, path: m.home)]) {
            $0.append(Sized(kb: 0, path: $0.last!.path + "/" + $1))
        }
    }

    var body: some View {
        Page {
            Heading(title: "Large folders", subtitle: "The biggest folders come first. Open one to see what is inside.")
            HStack(spacing: 6) {
                ForEach(crumbs) { crumb in
                    let name = crumb.path == m.home ? "Home" : (crumb.path as NSString).lastPathComponent
                    if crumb.path != m.home {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    if crumb.path == current { Text(name).fontWeight(.semibold) } else { Button(name) { dir = crumb.path }.buttonStyle(.link) }
                }
                Spacer()
                if loading {
                    Text("Still measuring folders…").foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                }
            }
            VStack(spacing: 2) { ForEach(items) { row($0) } }
            if !loading && items.isEmpty { Text("This folder is empty.").foregroundStyle(.secondary) }
            if !loading && restKB >= 1024 { Text("Everything else in this folder adds up to \(size(restKB)).").foregroundStyle(.secondary) }
        }
        .task(id: "\(current)|\(m.generation)") {
            loading = true
            await m.open(current)
            if Task.isCancelled { return }
            if !items.contains(where: { $0.path == picked }) { picked = items.first?.path }
            loading = false
        }
    }

    private func row(_ item: Sized) -> some View {
        let on = picked == item.path
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir)
        return VStack(alignment: .leading, spacing: 0) {
            Button { picked = item.path } label: {
                HStack(spacing: 14) {
                    Image(systemName: isDir.boolValue ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 20)
                    Text((item.path as NSString).lastPathComponent).fontWeight(on ? .semibold : .regular)
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    Bar(fraction: Double(item.kb) / Double(max(1, items.first?.kb ?? 1)), on: on)
                    Text(size(item.kb)).monospacedDigit().frame(width: sizeColumn, alignment: .trailing)
                }
                .padding(.horizontal, 14).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if on {
                HStack(spacing: 10) {
                    if let known = m.row(at: item.path) {
                        Button("Clean up…") { m.selected = [known.id]; m.tab = .clean; m.confirming = true }
                            .buttonStyle(Primary()).disabled(m.steps != nil).help("\(known.name) can be cleaned.")
                    }
                    if isDir.boolValue { Button("Open") { dir = item.path } }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
                }
                .controlSize(.large).padding(.leading, 48).padding(.bottom, 12)
            }
        }
        .background(on ? tinted : .clear, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct Bar: View {
    let fraction: Double
    var on = false

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(on ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.3)))
                    .frame(width: max(4, g.size.width * fraction))
            }
        }
        .frame(height: 6)
    }
}

// MARK: Old builds

struct OldView: View {
    @EnvironmentObject var m: Model
    @AppStorage("oldRoot") private var root = ""
    @AppStorage("oldDays") private var days = 30
    @State private var picked: Set<String> = []
    @State private var loading = false
    @State private var failure: String?

    private var folder: String { root.isEmpty ? m.home + "/udd" : root }   // the tool's default root

    var body: some View {
        let found = m.old ?? []
        let chosen = found.filter { picked.contains($0.path) }
        VStack(spacing: 0) {
            Page {
                Heading(title: "Old builds", subtitle: "Folders such as node_modules and build output in projects you have not touched for a while. They come back when you install or build again.")
                HStack(spacing: 20) {
                    HStack(spacing: 10) {
                        Text("Look in").foregroundStyle(.secondary)
                        Button { choose() } label: { Label(folder.replacingOccurrences(of: m.home, with: "~"), systemImage: "folder") }
                    }
                    Picker("Not changed for", selection: $days) {
                        ForEach([30, 60, 90], id: \.self) { Text("\($0) days").tag($0) }
                    }
                    .fixedSize()
                    Spacer()
                    if loading {
                        Text("Still searching…").foregroundStyle(.secondary)
                        ProgressView().controlSize(.small)
                    }
                }
                .controlSize(.large)
                if let failure { Text(failure).caption() }
                VStack(spacing: 4) { ForEach(found) { row($0) } }
                if !loading && found.isEmpty { Text("Nothing old in this folder.").foregroundStyle(.secondary) }
            }
            Footer(title: chosen.isEmpty ? "Nothing selected" : "\(size(chosen.reduce(0) { $0 + $1.kb })) selected",
                   subtitle: chosen.isEmpty ? "Tick the folders you want to remove." : "\(chosen.count) \(chosen.count == 1 ? "folder" : "folders"). You can put them back from the Trash.",
                   action: "Move to Trash", enabled: !chosen.isEmpty) { trash(chosen) }
        }
        .task(id: "\(folder)|\(days)|\(m.generation)") { await load() }
    }

    private func load() async {
        loading = true
        await m.findOld(root: folder, days: days)
        if Task.isCancelled { return }
        picked.formIntersection((m.old ?? []).map(\.path))
        loading = false
    }

    private func trash(_ items: [Sized]) {
        failure = nil
        for item in items {
            do { try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil) }
            catch { failure = "Could not move \((item.path as NSString).lastPathComponent) to the Trash: \(error.localizedDescription)" }
        }
        m.diskChanged()   // the list reloads on the new generation
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { root = url.path }
    }

    private func row(_ item: Sized) -> some View {
        let rel = item.path.hasPrefix(folder + "/") ? String(item.path.dropFirst(folder.count + 1)) : item.path
        let changed = (try? FileManager.default.attributesOfItem(atPath: item.path))?[.modificationDate] as? Date
        return HStack(spacing: 14) {
            Toggle(isOn: Binding(get: { picked.contains(item.path) },
                                 set: { if $0 { picked.insert(item.path) } else { picked.remove(item.path) } })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text((rel as NSString).deletingLastPathComponent).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.head)
                    Text((rel as NSString).lastPathComponent).caption()
                }
                .padding(.leading, 6)
            }
            .toggleStyle(.checkbox)
            Spacer()
            if let changed {
                Text(RelativeDateTimeFormatter().localizedString(for: changed, relativeTo: Date())).caption()
            }
            Text(size(item.kb)).monospacedDigit().frame(width: sizeColumn, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(picked.contains(item.path) ? tinted : .clear, in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: Activity

struct ActivityView: View {
    @EnvironmentObject var m: Model
    @State private var ask: Ask?

    /// A stop or quit waiting for the user's yes.
    struct Ask {
        let title: String, action: String, run: () async -> Void
    }

    var body: some View {
        Page {
            Heading(title: m.verdict.title, subtitle: m.verdict.detail)
            if let problem = m.activityProblem { Text(problem).caption() }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Local stack").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop all") {
                        let items = m.stack
                        ask = Ask(title: "Stop all \(items.count) items?", action: "Stop all") { await m.stop(items) }
                    }
                    .opacity(m.stack.isEmpty ? 0 : 1).disabled(m.stack.isEmpty)
                }
                if m.stack.isEmpty { Text("No dev servers, containers, simulators or emulators are running.").caption() }
                ForEach(m.stack) { stackRow($0) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Heaviest apps").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).padding(.bottom, 4)
                ForEach(m.procs) { procRow($0) }
            }
        }
        .task { await poll() }
        .confirmationDialog(ask?.title ?? "", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), titleVisibility: .visible) {
            if let ask { Button(ask.action, role: .destructive) { Task { await ask.run() } } }
        }
    }

    private func poll() async {
        while !Task.isCancelled {
            await m.refreshActivity()
            do { try await Task.sleep(nanoseconds: refreshSeconds * 1_000_000_000) } catch { return }
        }
    }

    private func stackRow(_ item: StackItem) -> some View {
        HStack(spacing: 14) {
            Image(systemName: stackIcons[item.kind] ?? "circle").foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                Text(item.detail.replacingOccurrences(of: m.home, with: "~")).caption().lineLimit(1).truncationMode(.head)
            }
            Spacer()
            Button("Stop") { Task { await m.stop([item]) } }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(tinted, in: RoundedRectangle(cornerRadius: 10))
    }

    private func procRow(_ proc: Proc) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Text(proc.name).lineLimit(1)
                Text("\(proc.count) \(proc.count == 1 ? "process" : "processes"), \(Int(proc.cpu.rounded()))% CPU").caption()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Bar(fraction: Double(proc.kb) / Double(max(1, m.procs.first?.kb ?? 1)))
            Text(size(proc.kb)).monospacedDigit().frame(width: sizeColumn, alignment: .trailing)
            Button("Quit") { ask = Ask(title: "Quit \(proc.name)?", action: "Quit") { await m.quit(proc) } }
                .opacity(proc.stoppable ? 1 : 0).disabled(!proc.stoppable)
        }
        .padding(.horizontal, 16).frame(minHeight: 48)
    }
}

// MARK: Menu bar

struct MenuView: View {
    @EnvironmentObject var m: Model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mac Bin Gone").caption()
                Text("\(size(m.cleanableKB)) can be freed").font(.system(size: 24, weight: .semibold))
                Text("This Mac has \(size(m.freeKB)) free.").caption()
            }
            StorageBar(legend: false)
            Button("Clean up…") { show(.clean) }.buttonStyle(Primary(wide: true))
            Divider()
            VStack(spacing: 0) {
                link("Large folders", detail: "", tab: .large)
                link("Old builds", detail: m.old.map { "\($0.count) found" } ?? "", tab: .old)
                link("Activity", detail: m.stack.isEmpty ? "" : "\(m.stack.count) running", tab: .activity)
            }
            Divider()
            HStack {
                Button("Scan again") { Task { await m.scan() } }.disabled(m.scanning)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(18).frame(width: 340)
        .task { await m.refreshActivity() }
    }

    private func link(_ title: String, detail: String, tab: Model.Tab) -> some View {
        Button { show(tab) } label: {
            HStack {
                Text(title)
                Spacer()
                Text(detail).caption()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func show(_ tab: Model.Tab) {
        m.tab = tab
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
