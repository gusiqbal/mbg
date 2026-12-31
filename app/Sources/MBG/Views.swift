import SwiftUI

let accent = Color(red: 0.145, green: 0.388, blue: 0.922)
let tinted = Color.primary.opacity(0.045)
let muted = Color.primary.opacity(0.7)   // for text next to the main text; the system's secondary colour is too faint for small text
let warning = Color.orange.opacity(0.22)

func size(_ kb: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(kb) * 1024, countStyle: .file)
}

/// Memory is counted in units of 1024, as in Activity Monitor: a Mac with 24 GB has 24 GB.
func memory(_ kb: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(kb) * 1024, countStyle: .memory)
}

/// The logo of AppIcon.svg on the pixels of an 18 pt picture at 2x, with fewer and larger pixels flying off.
/// A template, so macOS draws it white or black to suit the menu bar.
let menuBarIcon: NSImage = {
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="36" height="36" viewBox="0 0 36 36">
    <rect x="8" y="5" width="7" height="5" rx="2" fill="none" stroke="#000" stroke-width="2"/>
    <rect x="1" y="8" width="20" height="3" rx="1.5"/>
    <path fill-rule="evenodd" d="M3 13 H15 V16 H18 V19 H21 L20 32 a3 3 0 0 1 -3 3 H7 a3 3 0 0 1 -3 -3 Z M7 18 a1 1 0 0 1 2 0 V30 a1 1 0 0 1 -2 0 Z M11 18 a1 1 0 0 1 2 0 V30 a1 1 0 0 1 -2 0 Z M15 21 a1 1 0 0 1 2 0 V30 a1 1 0 0 1 -2 0 Z"/>
    <rect x="17" y="13" width="2" height="2"/><rect x="20" y="14" width="3" height="3"/><rect x="23" y="9" width="3" height="3"/>
    <rect x="26" y="4" width="3" height="3"/><rect x="29" y="8" width="2" height="2"/><rect x="31" y="1" width="2" height="2"/>
    </svg>
    """
    let image = NSImage(data: Data(svg.utf8)) ?? NSImage(systemSymbolName: "trash", accessibilityDescription: nil)!
    image.size = NSSize(width: 18, height: 18)
    image.isTemplate = true
    return image
}()

@main struct MBGApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        Window("Mac Bin Gone", id: "main") {
            ContentView().environmentObject(model).tint(accent).task { await model.start() }
        }
        .defaultSize(width: 1180, height: 820)
        MenuBarExtra {
            MenuView().environmentObject(model).tint(accent)
        } label: {
            Image(nsImage: menuBarIcon).accessibilityLabel("Mac Bin Gone")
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
        .frame(minWidth: 780, minHeight: 560)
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
    /// The 13pt quieter text every explanatory line uses.
    func caption() -> some View { font(.system(size: 13)).foregroundStyle(muted) }
}

/// The headline of a tab, what it is doing, and its buttons.
struct TabHeader<Actions: View>: View {
    let title: String, detail: String
    var busy: String?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 22, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                HStack(spacing: 8) {
                    if let busy { ProgressView().controlSize(.small); Text(busy) }
                    Text(detail).monospacedDigit()
                }
                .caption().lineLimit(2)
            }
            Spacer()
            actions
        }
        .controlSize(.large).padding(.horizontal, 20).padding(.vertical, 14)
    }
}

/// A number in a table column.
func number(_ text: String, bold: Bool = false) -> some View {
    Text(text).monospacedDigit().fontWeight(bold ? .medium : .regular).lineLimit(1).frame(maxWidth: .infinity, alignment: .trailing)
}

// MARK: Clean up

struct CleanView: View {
    @EnvironmentObject var m: Model

    var body: some View {
        if m.steps != nil { RunView() } else { chooser }
    }

    private var chooser: some View {
        ChoicePage(title: m.problem ?? "\(size(m.cleanableKB)) can be freed",
                   detail: "This Mac has \(size(m.freeKB)) free of \(size(m.totalKB)).",
                   busy: m.scanning ? "Still measuring folders…" : nil,
                   notice: m.oneDriveLogsKB.map { kb in
                       .init(text: "OneDrive logs take up \(size(kb)). If they keep growing, quit OneDrive first, then clean them.", action: "Tick") { m.selected.insert("onedrive-logs") }
                   },
                   groups: groups, empty: m.scanning ? "Measuring what can be cleaned…" : "There is nothing to clean.",
                   hint: "Tick what you want to remove.", outcome: "This Mac would have about \(size(m.freeKB + m.picked.reduce(0) { $0 + m.kb($1) })) free.",
                   ticked: $m.selected, closed: ["group " + Self.nothing]) {
            Button("Clean up…") { m.confirming = true }.buttonStyle(.borderedProminent).disabled(m.picked.isEmpty)
                .help(m.picked.isEmpty ? "Tick something in the list first" : "Asks once more before anything is removed")
        }
    }

    private static let nothing = "Nothing to clean"

    private var groups: [ChoiceGroup] {
        let full = m.groups.map { group in ChoiceGroup(name: group.name, note: group.desc, icon: group.icon, items: m.rows(in: group).map(choice)) }.filter { !$0.items.isEmpty }
        let empty = m.groups.flatMap(m.emptyRows).map(choice)
        return m.scanning || empty.isEmpty ? full : full + [ChoiceGroup(name: Self.nothing, note: "Less than 1 MB each.", icon: "checkmark", items: empty, tickable: false)]
    }

    private func choice(_ row: Row) -> Choice {
        let paths = row.keys.first.flatMap { m.entries[$0]?.paths } ?? []
        return Choice(id: row.id, name: row.name, note: row.note, kb: m.kb(row), paths: paths,
                      removal: "Deleted for good, not moved to the Trash.", commands: m.commands(for: row), warn: row.warn)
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
                Text("Free up \(size(rows.reduce(0) { $0 + m.kb($1) }))?").font(.system(size: 17, weight: .semibold)).monospacedDigit()
                Text("\(rows.count == 1 ? "This item" : "These \(rows.count) items") will be removed.").caption()
            }
            ViewThatFits(in: .vertical) { list(rows); ScrollView { list(rows) } }
                .frame(maxHeight: 300).background(tinted, in: RoundedRectangle(cornerRadius: 8))
            DisclosureGroup("Show the commands that will run", isExpanded: $showCommands) {
                Text(rows.flatMap { m.commands(for: $0) }.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(muted).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            .font(.system(size: 13))
            Text("Removed files do not go to the Trash, so this cannot be undone.").caption()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.controlSize(.large).keyboardShortcut(.cancelAction)
                Button("Clean up") { dismiss(); Task { await m.clean() } }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 440)
    }

    private func list(_ rows: [Row]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.name)
                        if row.warn { Text(row.note).caption() }
                    }
                    Spacer()
                    number(size(m.kb(row))).fixedSize()
                }
                .padding(.vertical, 5)
            }
        }
        .font(.system(size: 13)).padding(.horizontal, 12).padding(.vertical, 5)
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
        VStack(spacing: 0) {
            TabHeader(title: m.finished ? "\(size(freed)) freed" : "\(size(freed)) freed so far",
                      detail: m.finished ? (failed == 0 ? "" : "\(failed) could not be removed. ") + "This Mac now has \(size(m.freeKB)) free of \(size(m.totalKB))."
                                         : "\(done) of \(steps.count) done. What is already removed stays removed.",
                      busy: m.finished ? nil : steps.first { $0.status == .running }.map { "Removing \($0.row.name)…" }) {
                if m.finished {
                    Button("Back to the list") { m.steps = nil }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button(m.stopping ? "Stopping after this item" : "Stop after this item") { m.stopping = true }.disabled(m.stopping)
                }
            }
            Divider()
            Table(steps) {
                TableColumn("Name") { step in HStack(spacing: 8) { icon(step.status).frame(width: 18); Text(step.row.name).lineLimit(1) } }.width(min: 200, ideal: 300)
                TableColumn("Result") { step in Text(result(step.status)).foregroundStyle(muted).lineLimit(1).help(result(step.status)) }.width(min: 160, ideal: 500)
                TableColumn("Freed") { step in number({ if case .done(let kb) = step.status { return size(kb) } else { return "" } }(), bold: true) }.width(min: 64, ideal: 80)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            Divider()
            DiskStrip(text: "Left to clean: \(size(m.cleanableKB)).", found: m.cleanableKB)
        }
    }

    @ViewBuilder private func icon(_ status: Step.Status) -> some View {
        switch status {
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle").foregroundStyle(.tint)
        case .failed: Image(systemName: "exclamationmark.triangle")
        case .waiting, .skipped: Image(systemName: "circle").foregroundStyle(muted)
        }
    }

    private func result(_ status: Step.Status) -> String {
        switch status {
        case .waiting: return "Waiting"
        case .running: return "Removing now"
        case .done: return "Removed"
        case .failed(let log): return "Failed: " + log.trimmingCharacters(in: .whitespacesAndNewlines)
        case .skipped: return "Not removed"
        }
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
                    .frame(width: max(2, g.size.width * fraction))
            }
        }
        .frame(height: 6)
    }
}

// MARK: Old builds

struct OldView: View {
    @EnvironmentObject var m: Model
    @AppStorage("oldRoot") private var root = ""
    @State private var ticked: Set<String> = []
    @State private var loading = false
    @State private var failure: String?

    private var folder: String { root.isEmpty ? m.home + "/udd" : root }   // the tool's default root

    var body: some View {
        let found = m.old ?? [], chosen = found.filter { ticked.contains($0.path) }
        ChoicePage(title: found.isEmpty && loading ? "Looking for build folders" : "\(size(found.reduce(0) { $0 + $1.kb })) in \(found.count) build \(found.count == 1 ? "folder" : "folders")",
                   detail: "Such as node_modules, oldest first. They come back when you install or build again.",
                   busy: loading ? "Still searching…" : nil,
                   notice: failure.map { .init(text: $0) },
                   groups: OldView.byAge(found).map { age, builds in ChoiceGroup(name: age.name, note: age.note, icon: "clock", items: builds.map(choice)) },
                   empty: loading ? "Looking in \(m.short(folder))…" : "There are no build folders of 10 MB or more in \(m.short(folder)).",
                   hint: "Tick the folders you want to remove.", outcome: "The space is free once you empty the Trash.",
                   ticked: $ticked) {
            Button { choose() } label: { Label(m.short(folder), systemImage: "folder").lineLimit(1) }.help("Choose another folder to look in")
            Button("Move to Trash") { trash(chosen) }.buttonStyle(.borderedProminent).disabled(chosen.isEmpty)
                .help(chosen.isEmpty ? "Tick something in the list first" : "You can put them back from the Trash")
        }
        .task(id: "\(folder)|\(m.generation)") { await load() }
    }

    private func choice(_ build: Sized) -> Choice {
        let project = (build.path as NSString).deletingLastPathComponent
        return Choice(id: build.path, name: project.hasPrefix(folder + "/") ? String(project.dropFirst(folder.count + 1)) : m.short(project),
                      note: [(build.path as NSString).lastPathComponent, day(build.changed)].filter { !$0.isEmpty }.joined(separator: ", "), kb: build.kb, paths: [build.path],
                      removal: "Moved to the Trash. Install or build again to get it back.")
    }

    struct Age { let days: Double, name: String; var note = "" }
    private static let ages = [
        Age(days: 90, name: "Not changed for 90 days"), Age(days: 30, name: "Changed 30 to 90 days ago"),
        Age(days: 7, name: "Changed 7 to 30 days ago"), Age(days: -.infinity, name: "Changed in the last 7 days", note: "You may still be working on these."),
    ]

    /// Oldest first; ages without a build folder are left out.
    static func byAge(_ builds: [Sized], now: Date = Date()) -> [(Age, [Sized])] {
        let groups = Dictionary(grouping: builds) { build in ages.firstIndex { now.timeIntervalSince(build.changed) >= $0.days * 86400 }! }
        return groups.sorted { $0.key < $1.key }.map { (ages[$0.key], $0.value) }
    }

    private func load() async {
        loading = true
        await m.findOld(root: folder)
        if Task.isCancelled { return }
        ticked.formIntersection((m.old ?? []).map(\.path))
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
            DiskBar(found: m.cleanableKB).frame(height: 10)
            Button { show(.clean) } label: { Text("Clean up…").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
            Divider()
            VStack(spacing: 0) {
                link("Large folders", detail: "", tab: .large)
                link("Old builds", detail: m.old.map { size($0.reduce(0) { $0 + $1.kb }) } ?? "", tab: .old)
                link("Activity", detail: m.stack.isEmpty ? "" : "\(m.stack.count) running", tab: .activity)
            }
            Divider()
            HStack {
                Button("Scan again") { Task { await m.scan() } }.disabled(m.scanning)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain).foregroundStyle(muted)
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
