import SwiftUI

/// Something to tick and remove: a cache in Clean up, a build folder in Old builds.
struct Choice: Identifiable {
    let id: String, name: String, note: String, kb: Int, paths: [String]
    let removal: String        // what happens to it
    var commands: [String] = []
    var warn = false
}

struct ChoiceGroup: Identifiable {
    let name: String, note: String, icon: String, items: [Choice]
    var tickable = true
    var id: String { "group " + name }
    var kb: Int { items.reduce(0) { $0 + $1.kb } }
}

/// The page Clean up and Old builds share: a list to tick, details of the selected line, and the disk to scale.
struct ChoicePage<Actions: View>: View {
    struct Notice { let text: String; var action: String?; var run: () -> Void = {} }

    @EnvironmentObject var m: Model
    let title: String, detail: String
    var busy: String?
    var notice: Notice?
    let groups: [ChoiceGroup]
    let empty: String          // shown when there are no groups
    let hint: String           // under the list while nothing is ticked
    let outcome: String        // and when something is, after its size
    @Binding var ticked: Set<String>
    @State var closed: Set<String> = []
    @ViewBuilder var actions: Actions
    @State private var picked: String?
    @State private var order = [KeyPathComparator(\Line.kb, order: .reverse)]

    /// A group, or one of the things in it.
    private struct Line: Identifiable {
        let id: String, name: String, note: String, kb: Int, share: Double
        let icon: String?, ids: [String]   // what its checkbox ticks
        let item: Choice?
        var warn: Bool { item?.warn == true }
    }

    private static var wideEnough: CGFloat { 960 }   // for the details to have a place of their own

    var body: some View {
        let found = groups.filter(\.tickable).reduce(0) { $0 + $1.kb }
        let chosen = groups.flatMap(\.items).filter { ticked.contains($0.id) }, kb = chosen.reduce(0) { $0 + $1.kb }
        GeometryReader { g in
            VStack(spacing: 0) {
                TabHeader(title: title, detail: detail, busy: busy) { actions }
                Divider()
                if let notice { bar(notice); Divider() }
                HSplitView {
                    table.frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                    if g.size.width >= Self.wideEnough {
                        ChoiceDetail(line: details).frame(minWidth: 260, idealWidth: 320, maxWidth: 340, maxHeight: .infinity)
                    }
                }
                Divider()
                DiskStrip(text: chosen.isEmpty ? hint : "\(chosen.count) ticked, \(size(kb)). \(outcome)", found: found, ticked: kb)
            }
        }
    }

    private func bar(_ notice: Notice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
            Text(notice.text).lineLimit(2)
            Spacer()
            if let action = notice.action { Button(action, action: notice.run) }
        }
        .font(.system(size: 13)).padding(.horizontal, 20).padding(.vertical, 8).background(warning)
    }

    // MARK: List

    private var lines: [Line] {
        let all = Double(max(1, groups.reduce(0) { $0 + $1.kb }))
        return groups.flatMap { group -> [Line] in
            let head = Line(id: group.id, name: "\(group.name) (\(group.items.count))", note: group.note, kb: group.kb, share: Double(group.kb) / all,
                            icon: group.icon, ids: group.tickable ? group.items.map(\.id) : [], item: nil)
            if closed.contains(group.id) { return [head] }
            return [head] + group.items.map {
                Line(id: $0.id, name: $0.name, note: $0.note.isEmpty ? $0.paths.map(m.short).joined(separator: ", ") : $0.note, kb: $0.kb, share: Double($0.kb) / all, icon: nil, ids: group.tickable ? [$0.id] : [], item: $0)
            }.sorted(using: order)
        }
    }

    private var table: some View {
        Table(lines, selection: $picked, sortOrder: $order) {
            TableColumn("Name", value: \.name) { name($0) }.width(min: 200, ideal: 230)
            TableColumn("Part of total", value: \.share) { line in
                HStack(spacing: 8) {
                    Bar(fraction: line.share)
                    Text(line.share.formatted(.percent.precision(.fractionLength(1)))).monospacedDigit().frame(width: 52, alignment: .trailing)
                }
            }
            .width(min: 90, ideal: 100)
            TableColumn("On disk", value: \.kb) { number(size($0.kb), bold: true) }.width(min: 64, ideal: 70)
            TableColumn("Details", value: \.note) { Text($0.note).foregroundStyle($0.id == picked ? .primary : muted).lineLimit(1).truncationMode($0.item?.note.isEmpty == true ? .middle : .tail).help($0.note) }.width(min: 120, ideal: 150)
        }
        .contextMenu(forSelectionType: String.self) { ids in PathMenu(path: item(ids.first)?.paths.first) } primaryAction: { ids in
            if let path = item(ids.first)?.paths.first { showInFinder(path) } else if let id = ids.first { toggle(id) }
        }
        .onSpace { if let line = lines.first(where: { $0.id == picked }) { tick(line.ids) } }
        .background { arrows }
        .overlay { if groups.isEmpty { Text(empty).foregroundStyle(muted) } }
    }

    private func name(_ line: Line) -> some View {
        let isOpen = !closed.contains(line.id)
        return HStack(spacing: 6) {
            Button { toggle(line.id) } label: {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain).opacity(line.item == nil ? 1 : 0).disabled(line.item != nil)
            .accessibilityLabel(isOpen ? "Close \(line.name)" : "Open \(line.name)")
            if !line.ids.isEmpty {
                Toggle(sources: line.ids.map(isTicked), isOn: \.self) { Text(line.name) }.toggleStyle(.checkbox).labelsHidden()
            }
            if let icon = line.icon { Image(systemName: icon).foregroundStyle(line.id == picked ? .primary : muted).frame(width: 18) }
            Text(line.name).fontWeight(line.item == nil ? .semibold : .regular).lineLimit(1).truncationMode(.middle).help(line.name)
            if line.warn { Tag(text: "Check first") }
        }
        .padding(.leading, line.item == nil ? 0 : 16)
    }

    private func isTicked(_ id: String) -> Binding<Bool> {
        Binding(get: { ticked.contains(id) }, set: { if $0 { ticked.insert(id) } else { ticked.remove(id) } })
    }

    private func tick(_ ids: [String]) {
        if ticked.isSuperset(of: ids) { ticked.subtract(ids) } else { ticked.formUnion(ids) }
    }

    private func item(_ id: String?) -> Choice? { groups.lazy.flatMap(\.items).first { $0.id == id } }

    private func toggle(_ id: String) {
        guard groups.contains(where: { $0.id == id }) else { return }
        if closed.remove(id) == nil { closed.insert(id) }
    }

    /// The left and right arrow keys close and open the selected group.
    private var arrows: some View {
        ZStack {
            Button("Open group") { if let picked { closed.remove(picked) } }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("Close group") {
                guard let group = groups.first(where: { $0.id == picked || $0.items.contains { $0.id == picked } }) else { return }
                if group.id == picked { closed.insert(group.id) } else { picked = group.id }
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
        }
        .opacity(0).accessibilityHidden(true)
    }

    private var details: ChoiceDetail.Subject? {
        if let item = item(picked) { return .init(name: item.name, kb: item.kb, note: item.note, item: item) }
        return groups.first { $0.id == picked }.map { .init(name: $0.name, kb: $0.kb, note: $0.note, item: nil) }
    }
}

/// Where the selected thing is, how it is removed and what is inside it.
private struct ChoiceDetail: View {
    struct Subject { let name: String, kb: Int, note: String, item: Choice? }

    @EnvironmentObject var m: Model
    let line: Subject?
    @State private var inside: [Node]?   // nil while it is being measured

    var body: some View {
        if let line {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(line.name).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                        Text(size(line.kb)).font(.system(size: 22, weight: .semibold)).monospacedDigit()
                        if !line.note.isEmpty { Text(line.note).caption() }
                    }
                    if let item = line.item { about(item) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            .task(id: "\(line.item?.id ?? "") \(m.generation)") {
                inside = nil
                // not for every line the arrow keys pass
                guard let item = line.item, (try? await Task.sleep(nanoseconds: 250_000_000)) != nil else { return }
                let found = await m.inside(item)
                if !Task.isCancelled { inside = found }
            }
        } else {
            Text("Select a line to see where it is, how it is removed and what is inside.")
                .caption().multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func about(_ item: Choice) -> some View {
        part("Where it is") {
            ForEach(item.paths, id: \.self) { path in
                HStack(alignment: .firstTextBaseline) {
                    Text(m.short(path)).textSelection(.enabled)
                    Spacer()
                    Button { showInFinder(path) } label: { Image(systemName: "folder").foregroundStyle(muted) }.buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show \(m.short(path)) in Finder")
                }
            }
        }
        part("How it is removed") {
            Text(item.removal)
            if !item.commands.isEmpty {
                Text(item.commands.joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).foregroundStyle(muted).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(tinted, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        part("Largest inside") {
            if let inside {
                if inside.isEmpty { Text("Nothing.").foregroundStyle(muted) }
                ForEach(inside) { node in
                    HStack(spacing: 8) {
                        Text(node.name).lineLimit(1).truncationMode(.middle).help(m.short(node.path))
                        Spacer(minLength: 0)
                        Bar(fraction: Double(node.kb) / Double(max(1, item.kb))).frame(width: 48)
                        Text(size(node.kb)).monospacedDigit().frame(width: 66, alignment: .trailing)
                    }
                }
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Measuring what is inside…").foregroundStyle(muted) }
            }
        }
    }

    private func part<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            content()
        }
        .font(.system(size: 13))
    }
}

/// The whole disk to scale: what is ticked, what else could go, other files and free space.
struct DiskStrip: View {
    @EnvironmentObject var m: Model
    let text: String, found: Int
    var ticked = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { Text(text).lineLimit(1); Spacer(minLength: 0); legend }
                VStack(alignment: .leading, spacing: 4) { Text(text).lineLimit(1).help(text); legend }
            }
            .font(.system(size: 12)).monospacedDigit()
            DiskBar(found: found, ticked: ticked).frame(height: 20)
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 14)
    }

    private var legend: some View {
        HStack(spacing: 16) {
            if ticked > 0 { key(DiskBar.ticked, "Ticked", ticked) }
            if found > ticked || ticked == 0 { key(DiskBar.found, ticked > 0 ? "Not ticked" : "Can be removed", found - ticked) }
            key(DiskBar.other, "Other files", max(0, m.totalKB - m.freeKB - found))
            key(DiskBar.free, "Free", m.freeKB)
        }
        .fixedSize()
    }

    private func key(_ color: Color, _ label: String, _ kb: Int) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 9).accessibilityHidden(true)
            Text(label).foregroundStyle(muted)
            Text(size(kb))
        }
    }
}

struct DiskBar: View {
    @EnvironmentObject var m: Model
    let found: Int
    var ticked = 0

    static let ticked = chart, found = chart.opacity(0.7), other = Color.primary.opacity(0.3), free = Color.primary.opacity(0.1)

    var body: some View {
        GeometryReader { g in
            let unit = max(0, g.size.width - 6) / CGFloat(max(1, m.totalKB))
            HStack(spacing: 2) {
                if ticked > 0 { Rectangle().fill(Self.ticked).frame(width: max(2, unit * CGFloat(ticked))) }
                if found > ticked { Rectangle().fill(Self.found).frame(width: max(2, unit * CGFloat(found - ticked))) }
                Rectangle().fill(Self.other).frame(width: unit * CGFloat(max(0, m.totalKB - m.freeKB - found)))
                Rectangle().fill(Self.free)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3)).accessibilityHidden(true)   // the numbers are in the text next to it
    }
}

struct PathMenu: View {
    let path: String?

    var body: some View {
        if let path {
            Button("Show in Finder") { showInFinder(path) }
            Button("Copy path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) }
        }
    }
}

/// Blank when there is no date.
func day(_ date: Date) -> String { date.timeIntervalSince1970 <= 0 ? "" : date.formatted(.dateTime.day().month(.abbreviated).year()) }

func showInFinder(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }

private extension View {
    /// The space bar, for the list that has the focus. On macOS 13 the checkboxes have to be clicked.
    @ViewBuilder func onSpace(_ run: @escaping () -> Void) -> some View {
        if #available(macOS 14, *) { onKeyPress(.space) { run(); return .handled } } else { self }
    }
}
