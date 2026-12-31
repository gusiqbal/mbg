import SwiftUI

/// The home folder as a list to open level by level, its file types, and a map of it to scale.
struct LargeView: View {
    enum Listing: String, CaseIterable, Identifiable {
        case folders = "Folders", files = "Largest files", types = "File types"
        var id: Self { self }
    }

    @EnvironmentObject var m: Model
    @State private var listing = Listing.folders
    @State private var open: Set<String> = []
    @State private var picked: String?
    @State private var revealed: String?   // picked on the map, so the list has to move to it
    @State private var ext: String?
    @State private var hovered: Node?
    @State private var loading = false
    @State private var order = [KeyPathComparator(\Node.kb, order: .reverse)]

    private static let wideEnough: CGFloat = 960   // for the file types to have a place of their own

    var body: some View {
        GeometryReader { g in content(wide: g.size.width >= Self.wideEnough) }
            .task(id: m.generation) {
                loading = true
                await m.listFolders()
                if !Task.isCancelled { loading = false }
            }
    }

    private func content(wide: Bool) -> some View {
        VStack(spacing: 0) {
            header(wide: wide).padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            VSplitView {
                HSplitView {
                    ScrollViewReader { list in
                        SwiftUI.Group {
                            if listing == .files { fileTable } else if listing == .types && !wide { typeTable } else { folderTable }
                        }
                        // after the list has taken in the folders that were opened around it
                        .onChange(of: revealed) { path in DispatchQueue.main.async { if let path { list.scrollTo(path, anchor: .center) } } }
                    }
                    .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                    if wide { typeTable.frame(minWidth: 220, idealWidth: 270, maxWidth: 380, maxHeight: .infinity) }
                }
                .frame(minHeight: 180, maxHeight: .infinity)
                VStack(spacing: 0) {
                    mapBar(wide: wide).padding(.horizontal, 20).frame(height: wide ? 34 : 52)
                    Treemap(picked: picked, ext: ext, hovered: $hovered) { reveal($0) }.padding([.horizontal, .bottom], 12)
                }
                .frame(minHeight: 140, idealHeight: 270, maxHeight: .infinity)
            }
        }
    }

    // MARK: Header

    private func header(wide: Bool) -> some View {
        let home = m.tree.homeNode
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(m.problem ?? "\(size(home.kb)) in your home folder").font(.system(size: 22, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                HStack(spacing: 8) {
                    if loading { ProgressView().controlSize(.small); Text(m.types.isEmpty ? "Still measuring folders…" : "Measuring again…") }
                    Text("\(home.files.formatted()) files in \(home.folders.formatted()) folders. This Mac has \(size(m.freeKB)) free of \(size(m.totalKB)).").monospacedDigit()
                }
                .caption().lineLimit(2)
            }
            Spacer()
            if let known = picked.flatMap(m.row(at:)) {
                Button("Clean up…") { m.selected = [known.id]; m.tab = .clean; m.confirming = true }
                    .disabled(m.steps != nil).help("\(known.name) can be cleaned.")
            }
            Button("Show in Finder") { if let picked { showInFinder(picked) } }.disabled(picked == nil)
            Picker("List", selection: Binding(get: { wide && listing == .types ? .folders : listing }, set: { listing = $0 })) { ForEach(Listing.allCases.filter { $0 != .types || !wide }) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .controlSize(.large)
    }

    /// What the pointer or the selection is on, and what the colours stand for.
    private func mapBar(wide: Bool) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        return layout {
            HStack(spacing: 10) {
                if let node = hovered ?? (ext == nil ? picked.flatMap(m.tree.node(at:)) : nil) {
                    Text(size(node.kb)).monospacedDigit().fontWeight(.semibold)
                    Text(short(node.isRest ? node.folder : node.path) + (node.isRest ? ", items under 1 MB" : "")).foregroundStyle(muted).truncationMode(.middle)
                } else if ext == nil {
                    Text("Point at a block to see what it is. Click it to find it in the list.").foregroundStyle(muted)
                } else {
                    Text("Only \(typeName(ext ?? "")) files stand out")
                }
                if ext != nil { Button("Show every type") { ext = nil }.controlSize(.small) }
            }
            .lineLimit(1)
            if wide { Spacer(minLength: 0) }
            HStack(spacing: 16) {
                ForEach(Kind.allCases) { kind in
                    HStack(spacing: 6) {
                        Swatch(kind: kind)
                        Text(kind.rawValue).foregroundStyle(muted)
                    }
                    .fixedSize()
                }
            }
        }
        .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Lists

    private var folderTable: some View {
        Table(m.tree.rows(open: open, order: order), selection: $picked, sortOrder: $order) {
            TableColumn("Name", value: \.name) { nameCell($0) }.width(min: 160, ideal: 196)
            TableColumn("Part of folder", value: \.share) { node in
                HStack(spacing: 8) {
                    Bar(fraction: node.share)
                    Text(node.share.formatted(.percent.precision(.fractionLength(1)))).monospacedDigit().frame(width: 46, alignment: .trailing)
                }
            }
            .width(min: 90, ideal: 104)
            TableColumn("On disk", value: \.kb) { number(size($0.kb), bold: true) }.width(min: 64, ideal: 74)
            TableColumn("File size", value: \.lengthKB) { number(size($0.lengthKB)) }.width(min: 64, ideal: 74)
            TableColumn("Files", value: \.files) { number($0.isDir || $0.isRest ? $0.files.formatted() : "") }.width(min: 50, ideal: 66)
            TableColumn("Folders", value: \.folders) { number($0.isDir || $0.isRest ? $0.folders.formatted() : "") }.width(min: 50, ideal: 60)
            TableColumn("Last change", value: \.changed) { number($0.isRest ? "" : day($0.changed)) }.width(min: 74, ideal: 84)
        }
        .contextMenu(forSelectionType: String.self) { paths in menu(paths.first) } primaryAction: { paths in
            if let path = paths.first { toggle(path) }
        }
        .overlay { if m.tree.homeNode.files == 0 { Text(loading ? "Measuring your home folder…" : "Your home folder is empty.").foregroundStyle(muted) } }
        .background { arrows }
    }

    private var fileTable: some View {
        let all = Double(max(1, m.tree.homeNode.kb))
        return Table(m.largestFiles.sorted(using: order), selection: $picked, sortOrder: $order) {
            TableColumn("Name", value: \.name) { node in
                HStack(spacing: 6) { Swatch(kind: Kind(ext: (node.name as NSString).pathExtension)); Text(node.name).lineLimit(1).truncationMode(.middle) }
            }
            .width(min: 160, ideal: 240)
            TableColumn("Part of home") { number((Double($0.kb) / all).formatted(.percent.precision(.fractionLength(1)))) }.width(min: 76, ideal: 80)
            TableColumn("On disk", value: \.kb) { number(size($0.kb), bold: true) }.width(min: 64, ideal: 74)
            TableColumn("File size", value: \.lengthKB) { number(size($0.lengthKB)) }.width(min: 64, ideal: 74)
            TableColumn("Last change", value: \.changed) { number(day($0.changed)) }.width(min: 74, ideal: 84)
            TableColumn("Folder", value: \.folder) { Text(short($0.folder)).foregroundStyle(quiet($0)).lineLimit(1).truncationMode(.middle) }.width(min: 120, ideal: 260)
        }
        .contextMenu(forSelectionType: String.self) { paths in menu(paths.first) } primaryAction: { paths in
            if let path = paths.first { showInFinder(path) }
        }
    }

    private var typeTable: some View {
        let all = Double(max(1, m.tree.homeNode.kb))
        return Table(m.types, selection: $ext) {
            TableColumn("Type") { type in
                HStack(spacing: 6) { Swatch(kind: Kind(ext: type.ext)); Text(typeName(type.ext)).lineLimit(1) }
            }
            .width(min: 80, ideal: 96)
            TableColumn("Share") { number((Double($0.kb) / all).formatted(.percent.precision(.fractionLength(1)))) }.width(min: 42, ideal: 46)
            TableColumn("On disk") { number(size($0.kb)) }.width(min: 60, ideal: 66)
            TableColumn("Files") { number($0.files.formatted()) }.width(min: 44, ideal: 56)
        }
        .overlay { if m.types.isEmpty && loading { Text("File types are added up last.").foregroundStyle(muted).padding() } }
    }

    private func nameCell(_ node: Node) -> some View {
        let isOpen = open.contains(node.path)
        return HStack(spacing: 5) {
            Button { toggle(node.path) } label: {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain).opacity(canOpen(node) ? 1 : 0).disabled(!canOpen(node))
            .accessibilityLabel(isOpen ? "Close \(node.name)" : "Open \(node.name)")
            if node.isDir { Image(systemName: "folder").foregroundStyle(quiet(node)).frame(width: 16) }
            else if node.isRest { Image(systemName: "ellipsis").foregroundStyle(quiet(node)).frame(width: 16) }
            else { Swatch(kind: Kind(ext: (node.name as NSString).pathExtension)).frame(width: 16) }
            Text(node.name).foregroundStyle(node.isRest ? quiet(node) : .primary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.leading, CGFloat(node.depth) * 16)
        .help(short(node.isRest ? node.folder : node.path))
    }

    /// The left and right arrow keys close and open the selected folder.
    private var arrows: some View {
        ZStack {
            Button("Open folder") { if let picked, canOpen(m.tree.node(at: picked)) { open.insert(picked) } }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("Close folder") {
                guard let picked else { return }
                if open.remove(picked) == nil, m.tree.node(at: (picked as NSString).deletingLastPathComponent) != nil { self.picked = (picked as NSString).deletingLastPathComponent }
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
        }
        .opacity(0).accessibilityHidden(true)
    }

    @ViewBuilder private func menu(_ path: String?) -> some View {
        if let path {
            Button("Show in Finder") { showInFinder(path) }
            Button("Copy path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) }
        }
    }

    private func number(_ text: String, bold: Bool = false) -> some View {
        Text(text).monospacedDigit().fontWeight(bold ? .medium : .regular).lineLimit(1).frame(maxWidth: .infinity, alignment: .trailing)
    }
    /// Nothing for an empty folder, which has no newest file.
    private func day(_ date: Date) -> String { date.timeIntervalSince1970 <= 0 ? "" : date.formatted(.dateTime.day().month(.abbreviated).year()) }
    /// Muted text is too faint on the colour of a selected row.
    private func quiet(_ node: Node) -> Color { node.id == picked ? .primary : muted }
    private func typeName(_ ext: String) -> String { ext.isEmpty ? "No extension" : "." + ext }
    private func short(_ path: String) -> String { path.hasPrefix(m.home) ? "~" + path.dropFirst(m.home.count) : path }
    private func canOpen(_ node: Node?) -> Bool { node.map { $0.isDir && $0.files + $0.folders > 0 } ?? false }
    private func showInFinder(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }

    private func toggle(_ path: String) {
        if open.remove(path) == nil, canOpen(m.tree.node(at: path)) { open.insert(path) }
    }

    /// Opens the folders around something on the map and selects it in the list.
    private func reveal(_ node: Node) {
        listing = .folders
        var dir = node.folder
        while dir.count > m.home.count { open.insert(dir); dir = (dir as NSString).deletingLastPathComponent }
        picked = node.path
        revealed = node.path
    }
}

/// The colour of a kind of file, next to its name.
struct Swatch: View {
    let kind: Kind
    var body: some View { RoundedRectangle(cornerRadius: 2).fill(kind.color).frame(width: 9, height: 9).accessibilityHidden(true) }
}
