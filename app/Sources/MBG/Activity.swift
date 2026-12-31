import SwiftUI

private let sampleSeconds = 3                 // how often the process list is read again
private let stackSeconds: UInt64 = 10         // the same for dev servers, containers and simulators
private let stackIcons = ["port": "network", "docker": "shippingbox", "sim": "iphone", "emu": "iphone"]

func rate(_ bytes: Double) -> String {
    bytes < 1000 ? "0 KB/s" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) + "/s"
}

func percent(_ share: Double) -> String { share.formatted(.percent.precision(.fractionLength(share > 0.0005 && share < 0.0995 ? 1 : 0))) }

/// What is running and how busy the Mac is: a rail with three pages.
struct ActivityView: View {
    enum Page: String, CaseIterable, Identifiable {
        case processes = "Processes", performance = "Performance", stack = "Local stack"
        var id: Self { self }
        var icon: String {
            switch self {
            case .processes: return "list.bullet.rectangle"
            case .performance: return "waveform.path.ecg"
            case .stack: return "server.rack"
            }
        }
    }

    /// A stop waiting for the user's yes.
    struct Ask {
        let title: String, detail: String, action: String, run: () async -> Void
    }

    @EnvironmentObject var m: Model
    @StateObject private var metrics = Metrics()
    @State private var page = Page.processes
    @State private var ask: Ask?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 4) {
                ForEach(Page.allCases) { item in
                    RailButton(title: item.rawValue, icon: item.icon, count: item == .stack && !m.stack.isEmpty ? m.stack.count : nil, on: page == item) { page = item }
                }
                Spacer()
            }
            .padding(10).frame(width: 186)
            Divider()
            VStack(spacing: 0) {
                switch page {
                case .processes: ProcessesPage(metrics: metrics, ask: $ask)
                case .performance: PerformancePage(metrics: metrics)
                case .stack: StackPage(ask: $ask)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await metrics.run() }
        .task { await m.watchProcesses(every: sampleSeconds) }
        .task {
            repeat { await m.refreshActivity() } while (try? await Task.sleep(nanoseconds: stackSeconds * 1_000_000_000)) != nil
        }
        .confirmationDialog(ask?.title ?? "", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), titleVisibility: .visible) {
            if let ask { Button(ask.action, role: .destructive) { Task { await ask.run() } } }
        } message: { Text(ask?.detail ?? "") }
    }
}

private struct RailButton: View {
    let title: String, icon: String, count: Int?, on: Bool, run: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: run) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 18)
                Text(title).fontWeight(on ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: 0)
                if let count { Text("\(count)").monospacedDigit().foregroundStyle(muted) }
            }
            .font(.system(size: 13)).padding(.horizontal, 12).frame(height: 34).contentShape(Rectangle())
            .background(Color.primary.opacity(on ? 0.08 : hover ? 0.04 : 0), in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .leading) { if on { Capsule().fill(.tint).frame(width: 3, height: 16) } }   // marks the open page
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The title line every page starts with.
private struct PageBar<Actions: View>: View {
    @EnvironmentObject var m: Model
    let title: String
    @ViewBuilder var actions: Actions

    var body: some View {
        let verdict = m.verdict
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 20, weight: .semibold))
                Text(m.activityProblem ?? (verdict.detail.isEmpty ? verdict.title : "\(verdict.title): \(verdict.detail)")).caption().lineLimit(1).help(verdict.detail)
            }
            Spacer()
            actions
        }
        .controlSize(.large).padding(.horizontal, 20).frame(height: 64)
    }
}

// MARK: Processes

private struct ProcessesPage: View {
    enum Column: String, CaseIterable, Identifiable {
        case cpu = "CPU", memory = "Memory", disk = "Disk", net = "Network"
        var id: Self { self }
    }

    @EnvironmentObject var m: Model
    @ObservedObject var metrics: Metrics
    @Binding var ask: ActivityView.Ask?
    @State private var search = ""
    @State private var sort: Column? = .memory   // nil: by name
    @State private var open: Set<String> = []
    @State private var picked: String?

    private static let width: CGFloat = 92

    private enum Target { case app(AppUse), proc(Proc, AppUse) }

    private var target: Target? {
        guard let picked else { return nil }
        if let app = m.apps.first(where: { "app " + $0.name == picked }) { return .app(app) }
        for app in m.apps { if let p = app.procs.first(where: { $0.id == picked }) { return .proc(p, app) } }
        return nil
    }

    var body: some View {
        PageBar(title: "Processes") {
            TextField("Search by name or process ID", text: $search).textFieldStyle(.roundedBorder).frame(width: 210)
            Button("End task") { end() }.disabled(!canEnd).help(canEnd ? "Ends what is selected in the list" : "Select an app or process that is yours to end")
        }
        header
        Divider()
        List(selection: $picked) {
            ForEach(AppUse.Section.allCases, id: \.self) { section in
                let apps = shown(section)
                if !apps.isEmpty {
                    Text("\(section.rawValue) (\(apps.count))").font(.system(size: 13, weight: .semibold)).foregroundStyle(muted)
                        .padding(.leading, 12).padding(.top, 10).padding(.bottom, 2).plainRow()
                    ForEach(apps) { app in
                        let isOpen = open.contains(app.name) || (!search.isEmpty && !matches(app.name))
                        row(app.use, name: app.name, count: app.procs.count, icon: app.icon, isOpen: isOpen, quiet: quiet("app " + app.name)) { if open.remove(app.name) == nil { open.insert(app.name) } }
                            .plainRow().tag("app " + app.name)
                        if isOpen && app.procs.count > 1 {
                            ForEach(app.procs.filter { search.isEmpty || matches(app.name) || matches($0) }.sorted { before(($0.use, $0.name), ($1.use, $1.name)) }) { p in
                                row(p.use, name: p.name, pid: p.pid, quiet: quiet(p.id)).plainRow().tag(p.id)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain).environment(\.defaultMinListRowHeight, 28)
        .onDeleteCommand { end() }
        .overlay {
            if m.apps.isEmpty { Text("Reading what is running…").foregroundStyle(muted) }
            else if !search.isEmpty && AppUse.Section.allCases.allSatisfy({ shown($0).isEmpty }) { Text("Nothing running matches \(search).").foregroundStyle(muted) }
        }
    }

    /// The whole Mac's use above each column. A click sorts by it.
    private var header: some View {
        HStack(spacing: 1) {
            Button { sort = nil } label: { Text(sort == nil ? "Name ↓" : "Name").caption().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).contentShape(Rectangle()) }
                .padding(.leading, 12)
            ForEach(Column.allCases) { column in
                Button { sort = column } label: {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(total(column)).font(.system(size: 15, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                        Text(column.rawValue + (sort == column ? " ↓" : "")).caption()
                    }
                    .padding(.trailing, 10).frame(width: Self.width, alignment: .trailing).frame(maxHeight: .infinity, alignment: .bottom)
                    .background(sort == column ? tinted : .clear).contentShape(Rectangle())
                }
                .help(help(column))
            }
        }
        .buttonStyle(.plain).padding(.horizontal, 8).padding(.bottom, 6).frame(height: 48)   // 8: what a list keeps free on both sides
    }

    private func total(_ column: Column) -> String {
        guard let s = metrics.history.last else { return " " }
        switch column {
        case .cpu: return percent(s.cpu)
        case .memory: return percent(Double(s.memory.used) / Double(metrics.ram))
        case .disk: return rate(s.read + s.written)
        case .net: return rate(s.received + s.sent)
        }
    }

    private func help(_ column: Column) -> String {
        switch column {
        case .cpu: return "Share of all \(metrics.cores) cores together"
        case .memory: return "Memory in use, of \(memory(metrics.ram / 1024))"
        case .disk: return "Read and written per second. macOS does not say this for processes of other users."
        case .net: return "Received and sent per second, without traffic inside this Mac"
        }
    }

    private func row(_ use: Usage, name: String, count: Int = 1, icon: NSImage? = nil, pid: Int32? = nil, isOpen: Bool = false, quiet: Color, toggle: (() -> Void)? = nil) -> some View {
        let cpu = use.cpu / 100 / Double(metrics.cores)
        return HStack(spacing: 1) {
            HStack(spacing: 6) {
                Button { toggle?() } label: {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 18, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(quiet).opacity(count > 1 ? 1 : 0).disabled(count < 2)
                .accessibilityLabel(isOpen ? "Hide the processes of \(name)" : "Show the processes of \(name)")
                if let icon { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                Text(name).lineLimit(1).truncationMode(.middle)
                if count > 1 { Text("(\(count))").foregroundStyle(quiet) }
                if let pid { Text(String(pid)).foregroundStyle(quiet).monospacedDigit() }
            }
            .padding(.leading, pid == nil ? 6 : 34).frame(maxWidth: .infinity, alignment: .leading)
            cell(cpu < 0.0005 ? "0%" : percent(cpu), cpu, quiet)
            cell(memory(use.kb), Double(use.kb) * 1024 / Double(metrics.ram), quiet)
            cell(rate(use.disk), use.disk / 200e6, quiet)   // a full tint at 200 MB a second
            cell(rate(use.net), use.net / 20e6, quiet)      // and at 20 MB a second
        }
        .font(.system(size: 13)).frame(height: 28)
    }

    /// Muted text is too faint on the colour of a selected row.
    private func quiet(_ tag: String) -> Color { tag == picked ? .primary : muted }

    /// The tint grows with the share, quickly at first, so that a busy process stands out in a long list.
    private func cell(_ text: String, _ share: Double, _ quiet: Color) -> some View {
        Text(text).monospacedDigit().lineLimit(1).foregroundStyle(text.hasPrefix("0 ") || text == "0%" ? quiet : .primary).padding(.trailing, 10)
            .frame(width: Self.width, height: 28, alignment: .trailing)
            .background(chart.opacity(0.05 + 0.45 * min(1, max(0, share)).squareRoot()))
    }

    private func matches(_ name: String) -> Bool { name.localizedCaseInsensitiveContains(search) }
    private func matches(_ p: Proc) -> Bool { matches(p.name) || p.id == search }

    private func shown(_ section: AppUse.Section) -> [AppUse] {
        m.apps.filter { $0.section == section && (search.isEmpty || matches($0.name) || $0.procs.contains(where: matches)) }.sorted { before(($0.use, $0.name), ($1.use, $1.name)) }
    }

    private func before(_ a: (use: Usage, name: String), _ b: (use: Usage, name: String)) -> Bool {
        let (x, y): (Double, Double)
        switch sort {
        case .cpu: (x, y) = (a.use.cpu, b.use.cpu)
        case .memory: (x, y) = (Double(a.use.kb), Double(b.use.kb))
        case .disk: (x, y) = (a.use.disk, b.use.disk)
        case .net: (x, y) = (a.use.net, b.use.net)
        case nil: (x, y) = (0, 0)
        }
        return x == y ? a.name.localizedStandardCompare(b.name) == .orderedAscending : x > y
    }

    private var canEnd: Bool {
        switch target {
        case .app(let app): return app.stoppable
        case .proc(let p, _): return p.stoppable
        case nil: return false
        }
    }

    private func end() {
        guard canEnd, let target else { return }
        switch target {
        case .app(let app):
            ask = .init(title: "End \(app.name)?", detail: app.icon == nil ? "This stops \(app.procs.count == 1 ? "its process" : "all \(app.procs.count) of its processes")." : "The app is asked to quit, so it can still ask you to save your work.",
                        action: "End task") { await m.quit(app) }
        case .proc(let p, let app):
            ask = .init(title: "End \(p.name) (\(p.pid))?", detail: "It is part of \(app.name). Work that is not saved in it is lost.", action: "End task") { await m.end([p]) }
        }
    }
}

private extension View {
    /// A list row without the margins and lines a list adds, so that the tinted cells touch.
    func plainRow() -> some View { listRowInsets(EdgeInsets()).listRowSeparator(.hidden) }
}

// MARK: Performance

private struct PerformancePage: View {
    /// One thing the Mac can run out of. `lines` are drawn over each other: the second one dashed.
    struct Resource: Identifiable {
        let name: String, device: String, now: String, axis: String
        let lines: [(name: String, values: [Double])]
        let top: Double, label: (Double) -> String
        let facts: [(String, String)]
        var id: String { name }
    }

    @EnvironmentObject var m: Model
    @ObservedObject var metrics: Metrics
    @State private var picked = "CPU"

    var body: some View {
        let all = resources, shown = all.first { $0.name == picked } ?? all[0]
        PageBar(title: "Performance") { EmptyView() }
        Divider()
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(spacing: 4) { ForEach(all) { card($0) } }.padding(10)
            }
            .frame(width: 220)
            Divider()
            detail(shown).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func card(_ r: Resource) -> some View {
        Button { picked = r.name } label: {
            HStack(spacing: 10) {
                Graph(resource: r, small: true).frame(width: 62, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name).font(.system(size: 13, weight: picked == r.name ? .semibold : .regular))
                    Text(r.now).font(.system(size: 12)).foregroundStyle(muted).monospacedDigit().lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(8).contentShape(Rectangle())
            .background(picked == r.name ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).accessibilityAddTraits(picked == r.name ? .isSelected : [])
    }

    private func detail(_ r: Resource) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(r.name).font(.system(size: 28, weight: .semibold))
                Spacer()
                Text(r.device).font(.system(size: 15)).foregroundStyle(muted)
            }
            Graph(resource: r, small: false).frame(minHeight: 150, maxHeight: 420)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 20, alignment: .topLeading)], alignment: .leading, spacing: 16) {
                ForEach(r.facts, id: \.0) { name, value in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).caption()
                        Text(value).font(.system(size: 17, weight: .medium)).monospacedDigit().lineLimit(2)
                    }
                }
            }
        }
    }

    private var resources: [Resource] {
        let h = metrics.history, now = h.last, ram = metrics.ram
        func bytes(_ n: Int?) -> String { n.map { memory($0 / 1024) } ?? "…" }
        func rates(_ name: String, _ device: String, _ a: (String, KeyPath<Sample, Double>), _ b: (String, KeyPath<Sample, Double>), _ facts: [(String, String)]) -> Resource {
            let one = h.map { $0[keyPath: a.1] }, two = h.map { $0[keyPath: b.1] }
            let both = "\(a.0) \(rate(one.last ?? 0))\n\(b.0) \(rate(two.last ?? 0))"
            return Resource(name: name, device: device, now: both, axis: "Transfer rate", lines: [(a.0, one), (b.0, two)], top: roundUp(max(100_000, (one + two).max() ?? 0)), label: rate,
                            facts: [(a.0, rate(one.last ?? 0)), (b.0, rate(two.last ?? 0))] + facts)
        }
        func share(_ name: String, _ device: String, _ now: String, _ axis: String, _ values: [Double], _ facts: [(String, String)]) -> Resource {
            Resource(name: name, device: device, now: now, axis: axis, lines: [(name, values)], top: 1, label: percent, facts: facts)
        }
        let used = now?.memory.used, health = m.health
        let up = DateComponentsFormatter()
        up.allowedUnits = [.day, .hour, .minute]; up.unitsStyle = .abbreviated
        return [
            share("CPU", metrics.chip, percent(now?.cpu ?? 0), "Share of all cores in use", h.map(\.cpu), [
                ("In use", percent(now?.cpu ?? 0)), ("User", percent(now?.user ?? 0)), ("System", percent(now?.system ?? 0)),
                ("Load, 1 minute", health?.load.formatted(.number.precision(.fractionLength(2))) ?? "…"),
                ("Processes", m.apps.isEmpty ? "…" : m.apps.reduce(0) { $0 + $1.procs.count }.formatted()),
                ("Up time", up.string(from: metrics.started, to: Date()) ?? ""), ("Cores", metrics.coreKinds),
            ]),
            share("Memory", bytes(ram), used.map { "\(percent(Double($0) / Double(ram)))\n\(bytes($0))" } ?? "…", "Share of memory in use", h.map { Double($0.memory.used) / Double(ram) }, [
                ("In use", bytes(used)), ("Available", bytes(used.map { ram - $0 })), ("Compressed", bytes(now?.memory.compressed)),
                ("Wired", bytes(now?.memory.wired)), ("Cached files", bytes(now?.memory.cached)), ("Swap in use", health.map { memory($0.swapKB) } ?? "…"),
            ]),
            rates("Disk", size(m.totalKB), ("Read", \.read), ("Write", \.written), [
                ("Free", size(m.freeKB)), ("In use", size(m.totalKB - m.freeKB)),
                ("Read since start-up", now.map { size($0.readTotal / 1024) } ?? "…"), ("Written since start-up", now.map { size($0.writtenTotal / 1024) } ?? "…"),
            ]),
            rates("Network", "Wi-Fi and Ethernet", ("Receive", \.received), ("Send", \.sent), []),
            share("GPU", metrics.chip, percent(now?.gpu ?? 0), "Share of the GPU in use", h.map(\.gpu), [("In use", percent(now?.gpu ?? 0)), ("Memory in use", bytes(now?.gpuBytes))]),
        ]
    }

    /// The next 1, 2 or 5 followed by zeros, so that the scale is a round number and does not change every second.
    private func roundUp(_ v: Double) -> Double {
        let unit = pow(10, floor(log10(v)))
        return ([1, 2, 5].first { $0 * unit >= v } ?? 10) * unit
    }
}

/// The last minute of one resource, newest on the right.
private struct Graph: View {
    let resource: PerformancePage.Resource, small: Bool
    @State private var pointer: CGFloat?

    var body: some View {
        if small { plot } else {
            VStack(spacing: 6) {
                HStack(spacing: 16) {
                    Text(reading ?? resource.axis)
                    if resource.lines.count > 1 {
                        ForEach(resource.lines.indices, id: \.self) { i in
                            HStack(spacing: 6) {
                                Path { $0.move(to: CGPoint(x: 0, y: 5)); $0.addLine(to: CGPoint(x: 18, y: 5)) }.stroke(chart, style: stroke(i)).frame(width: 18, height: 10)
                                Text(resource.lines[i].name)
                            }
                        }
                    }
                    Spacer()
                    Text(resource.label(resource.top))
                }
                plot
                HStack { Text("\(Metrics.seconds) seconds ago"); Spacer(); Text("Now") }
            }
            .font(.system(size: 12)).foregroundStyle(muted).monospacedDigit()
        }
    }

    private func stroke(_ line: Int) -> StrokeStyle { StrokeStyle(lineWidth: small ? 1 : 1.5, lineJoin: .round, dash: line == 0 || small ? [] : [4, 3]) }

    /// The value under the pointer, in words.
    private var reading: String? {
        guard let pointer, let count = resource.lines.first?.values.count else { return nil }
        let ago = Int((1 - pointer) * Double(Metrics.seconds - 1) + 0.5), i = count - 1 - ago
        guard i >= 0 else { return nil }
        let values = resource.lines.map { ($0.name == resource.name ? "" : $0.name + " ") + resource.label($0.values[i]) }
        return "\(ago) s ago: " + values.joined(separator: ", ")
    }

    private var plot: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack(alignment: .topLeading) {
                if !small {
                    Path { p in   // a line for every quarter of the scale and every 10 seconds, to read the graph by
                        for i in 1..<4 { p.move(to: CGPoint(x: 0, y: h * CGFloat(i) / 4)); p.addLine(to: CGPoint(x: w, y: h * CGFloat(i) / 4)) }
                        for i in 1..<6 { p.move(to: CGPoint(x: w * CGFloat(i) / 6, y: 0)); p.addLine(to: CGPoint(x: w * CGFloat(i) / 6, y: h)) }
                    }
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                }
                ForEach(resource.lines.indices, id: \.self) { i in
                    let points = points(resource.lines[i].values, g.size)
                    if i == 0, let first = points.first, let last = points.last {
                        Path { $0.addLines([CGPoint(x: first.x, y: h)] + points + [CGPoint(x: last.x, y: h)]) }.fill(chart.opacity(0.14))
                    }
                    Path { $0.addLines(points) }.stroke(chart, style: stroke(i))
                }
                if !small, let pointer { Rectangle().fill(Color.primary.opacity(0.5)).frame(width: 1, height: h).offset(x: pointer * w) }
                Rectangle().strokeBorder(Color.primary.opacity(small ? 0.2 : 0.25), lineWidth: 1)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if small { return }
                if case .active(let p) = phase { pointer = min(1, max(0, p.x / max(1, w))) } else { pointer = nil }
            }
        }
        .accessibilityElement().accessibilityLabel("\(resource.name), \(resource.now)")
    }

    private func points(_ values: [Double], _ size: CGSize) -> [CGPoint] {
        let step = size.width / CGFloat(Metrics.seconds - 1), start = Metrics.seconds - values.count
        return values.enumerated().map { CGPoint(x: CGFloat(start + $0) * step, y: size.height * (1 - min(1, $1 / resource.top))) }
    }
}

// MARK: Local stack

private struct StackPage: View {
    @EnvironmentObject var m: Model
    @Binding var ask: ActivityView.Ask?

    var body: some View {
        PageBar(title: "Local stack") {
            Button("Stop all") {
                let items = m.stack
                ask = .init(title: items.count == 1 ? "Stop \(items[0].name)?" : "Stop all \(items.count) items?", detail: "Dev servers, containers, simulators and emulators in this list are stopped.", action: "Stop all") { await m.stop(items) }
            }
            .disabled(m.stack.isEmpty)
        }
        Divider()
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if m.stack.isEmpty { Text("No dev servers, containers, simulators or emulators are running.").foregroundStyle(muted).padding(.vertical, 8) }
                ForEach(m.stack) { row($0) }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ item: StackItem) -> some View {
        HStack(spacing: 14) {
            Image(systemName: stackIcons[item.kind] ?? "circle").foregroundStyle(muted).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                Text(item.detail.replacingOccurrences(of: m.home, with: "~")).caption().lineLimit(1).truncationMode(.head)
            }
            Spacer()
            Button("Stop") { Task { await m.stop([item]) } }.accessibilityLabel("Stop \(item.name)")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(tinted, in: RoundedRectangle(cornerRadius: 8))
    }
}
