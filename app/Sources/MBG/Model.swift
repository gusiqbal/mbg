import AppKit
import Combine

/// One line of `mbg items`: a junk location the command-line tool knows how to clean.
struct Entry {
    var kb: Int
    let key: String, paths: [String], cmd: String

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, let kb = Int(f[1]) else { return nil }
        key = f[0]; self.kb = kb; paths = f[2].components(separatedBy: ";"); cmd = f[3]
    }
}

/// What the app shows for one or more of the tool's items.
struct Row: Identifiable {
    let name: String, keys: [String]
    var note = "", warn = false
    var id: String { keys[0] }
}

struct Group: Identifiable {
    let name: String, desc: String, icon: String, rows: [Row]
    var id: String { name }
}

/// Plain-language names for the tool's keys. The tool stays the source of paths and commands.
let catalog = [
    Group(name: "Build caches", desc: "Rebuilt or downloaded again the next time you build.", icon: "hammer", rows: [
        Row(name: "Go build cache", keys: ["go-build"]),
        Row(name: "Xcode build data", keys: ["xcode-derived"]),
        Row(name: "Gradle", keys: ["gradle-cache"]),
        Row(name: "Go modules", keys: ["go-mod"]),
        Row(name: "npm", keys: ["npm"]),
        Row(name: "Yarn", keys: ["yarn"]),
        Row(name: "Homebrew", keys: ["brew"]),
    ]),
    Group(name: "Simulators and emulators", desc: "Phone simulators and their support files.", icon: "iphone", rows: [
        Row(name: "iOS simulators", keys: ["simulators"], note: "Only removes simulators Xcode can no longer use."),
        Row(name: "iOS device support", keys: ["ios-support"], note: "Created again when you connect a device."),
        Row(name: "Android emulators", keys: ["android-avd"], note: "Deletes every emulator you have set up.", warn: true),
        Row(name: "Claude simulator builds", keys: ["claude-sim"]),
    ]),
    Group(name: "Docker", desc: "Build cache and images that no container is using.", icon: "shippingbox", rows: [
        // ponytail: both keys measure the same Docker folder, so the row shows the first key's size once
        Row(name: "Docker", keys: ["docker-build", "docker-images"], note: "The size is all Docker data; what a container uses is kept."),
    ]),
    Group(name: "App caches and logs", desc: "Temporary files and logs left behind by apps.", icon: "app.dashed", rows: [
        Row(name: "Claude virtual machines", keys: ["claude-vm"]),
        Row(name: "Other app caches", keys: ["user-caches"]),
        Row(name: "Browser caches", keys: ["browser-cache"], note: "Chrome and Edge."),
        Row(name: "OneDrive logs", keys: ["onedrive-logs"]),
        Row(name: "Codex", keys: ["codex-cache"]),
    ]),
]

/// Rows under 1 MB are listed as "nothing to clean" instead of shown.
private let smallestShownKB = 1024
private let oneDriveWarnKB = 1 << 20   // 1 GB
private let lowDiskKB = 10 << 20       // 10 GB
private let overloadPerCore = 2.0      // 1-minute load per core above which the Mac feels slow

/// A build folder (a line of `mbg old`) and when it last changed.
struct Sized: Identifiable {
    let kb: Int, path: String, changed: Date
    var id: String { path }

    init(kb: Int, path: String, changed: Date? = nil) {
        self.kb = kb; self.path = path
        self.changed = changed ?? (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date ?? .distantPast
    }

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 1)
        guard f.count == 2, let kb = Int(f[0]) else { return nil }
        self.init(kb: kb, path: String(f[1]))
    }
}

/// A file or folder in the home folder (a line of `mbg tree`).
struct Node: Identifiable {
    let path: String, isDir: Bool
    let kb: Int, lengthKB: Int   // on disk, and as the files themselves say
    let files: Int, folders: Int, changed: Date
    var depth = 0, share = 0.0   // where it is in the list, and how much of its folder it takes up
    var isRest = false           // everything in a folder that is too small for a line of its own
    var id: String { path }
    var name: String { isRest ? "Items under 1 MB" : (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }

    init(path: String, isDir: Bool, kb: Int, lengthKB: Int, files: Int, folders: Int, changed: Date) {
        self.path = path; self.isDir = isDir; self.kb = kb; self.lengthKB = lengthKB
        self.files = files; self.folders = folders; self.changed = changed
    }

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 5)
        guard f.count == 6, let kb = Int(f[0]), let length = Int(f[1]), let files = Int(f[2]), let folders = Int(f[3]), let changed = Double(f[4]) else { return nil }
        let isDir = f[5].last == "/"
        self.init(path: String(isDir ? f[5].dropLast() : f[5]), isDir: isDir, kb: kb, lengthKB: length, files: files, folders: folders, changed: Date(timeIntervalSince1970: changed))
    }
}

/// What the home scan found, as far as it has got.
struct Tree {
    let home: String
    var folders: [String: [Node]] = [:]   // what is in each folder, biggest first
    var version = 0                       // goes up with every change

    /// The home folder itself.
    var homeNode: Node {
        let all = folders[home] ?? []
        return Node(path: home, isDir: true, kb: all.reduce(0) { $0 + $1.kb }, lengthKB: all.reduce(0) { $0 + $1.lengthKB },
                    files: all.reduce(0) { $0 + $1.files }, folders: all.reduce(0) { $0 + $1.folders + ($1.isDir ? 1 : 0) }, changed: all.map(\.changed).max() ?? .distantPast)
    }

    /// What is in a folder, biggest first, ending with one line for all that is too small to be listed.
    func contents(of dir: Node) -> [Node] {
        var all = folders[dir.path] ?? []
        let listed = Node(path: "", isDir: true, kb: all.reduce(0) { $0 + $1.kb }, lengthKB: all.reduce(0) { $0 + $1.lengthKB },
                          files: all.reduce(0) { $0 + $1.files }, folders: all.reduce(0) { $0 + $1.folders + ($1.isDir ? 1 : 0) }, changed: dir.changed)
        if dir.files > listed.files || dir.folders > listed.folders {
            var rest = Node(path: dir.path + "/", isDir: false, kb: max(0, dir.kb - listed.kb), lengthKB: max(0, dir.lengthKB - listed.lengthKB),
                            files: dir.files - listed.files, folders: dir.folders - listed.folders, changed: dir.changed)
            rest.isRest = true
            all.append(rest)
        }
        return all
    }

    /// The lines of the folder list: what is in home, and under each open folder what is in that.
    func rows(open: Set<String>, order: [KeyPathComparator<Node>]) -> [Node] {
        var rows: [Node] = []
        func add(_ dir: Node, _ depth: Int) {
            for var node in contents(of: dir).sorted(using: order) {
                node.depth = depth
                node.share = Double(node.kb) / Double(max(1, dir.kb))
                rows.append(node)
                if open.contains(node.path) { add(node, depth + 1) }
            }
        }
        add(homeNode, 0)
        return rows
    }

    func node(at path: String) -> Node? {
        let dir = (path as NSString).deletingLastPathComponent
        return folders[dir]?.first { $0.path == path }
    }
}

/// All files with one extension added up (a line of `mbg tree` that starts with "ext").
struct FileType: Identifiable {
    let ext: String, kb: Int, files: Int
    var id: String { ext }

    init?(_ line: String) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard f.count == 4, f[0] == "ext", let kb = Int(f[1]), let files = Int(f[2]) else { return nil }
        self.kb = kb; self.files = files; ext = String(f[3])
    }
}

struct Step: Identifiable {
    enum Status: Equatable { case waiting, running, done(Int), failed(String), skipped }
    let row: Row
    var status = Status.waiting
    var id: String { row.id }
}

/// What a process, or an app with all its processes, is using.
struct Usage {
    var kb = 0, cpu = 0.0, disk = 0.0, net = 0.0   // cpu in % of one core; disk and net in bytes a second

    static func + (a: Usage, b: Usage) -> Usage {
        Usage(kb: a.kb + b.kb, cpu: a.cpu + b.cpu, disk: a.disk + b.disk, net: a.net + b.net)
    }
}

/// A line of `mbg procs`.
struct Proc: Identifiable {
    let pid: Int32, use: Usage, stoppable: Bool, app: String, name: String
    var id: String { String(pid) }

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 8, let pid = Int32(f[0]), let kb = Int(f[1]), let cpu = Double(f[2]), let disk = Double(f[3]), let net = Double(f[4]) else { return nil }
        self.pid = pid; use = Usage(kb: kb, cpu: cpu, disk: disk, net: net); stoppable = f[5] == "1"; app = f[6]; name = f[7]
    }
}

/// One app with its processes, heaviest first.
struct AppUse: Identifiable {
    enum Section: String, CaseIterable { case apps = "Apps", background = "Background processes", system = "macOS processes" }
    let name: String, procs: [Proc], use: Usage, section: Section, icon: NSImage?
    var stoppable: Bool { procs.allSatisfy(\.stoppable) }
    var id: String { name }
}

/// A dev server, container, simulator or emulator that is running (a line of `mbg stack`).
struct StackItem: Identifiable {
    let kind: String, ref: String, name: String, detail: String
    var id: String { kind + ref }

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4 else { return nil }
        kind = f[0]; ref = f[1]; name = f[2]; detail = f[3]
    }
}

/// How loaded the Mac is (the line of `mbg sys`).
struct Health {
    let swapKB: Int, ramKB: Int, load: Double, cores: Int, freePercent: Int

    init?(_ line: String) {
        let f = line.split(separator: "\t").map(String.init)
        guard f.count == 5, let swap = Int(f[0]), let ram = Int(f[1]), let load = Double(f[2]), let cores = Int(f[3]), let free = Int(f[4]) else { return nil }
        swapKB = swap; ramKB = ram; self.load = load; self.cores = cores; freePercent = free
    }
}

/// Runs the bundled `mbg` tool and the clean commands it lists.
struct Shell: Sendable {
    let tool: String
    var env: [String: String]

    private func process(_ exe: String, _ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; p.environment = env
        p.standardInput = FileHandle.nullDevice
        return p
    }

    /// Runs to the end; `out` is stdout and stderr together.
    func run(_ exe: String, _ args: [String]) async -> (ok: Bool, out: String) {
        await Task.detached {
            let p = process(exe, args), pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            guard (try? p.run()) != nil else { return (false, "Could not start \(exe)") }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
        }.value
    }

    /// Runs a clean command as it was shown. The `mbg rm` in it is the bundled tool, whatever else is on PATH.
    func bash(_ cmd: String) async -> (ok: Bool, out: String) {
        var shell = self
        shell.env["PATH"] = (tool as NSString).deletingLastPathComponent + ":" + (env["PATH"] ?? "")
        return await shell.run("/bin/bash", ["-c", cmd])
    }

    func mbg(_ args: String...) async -> [String] {
        await run(tool, args).out.split(separator: "\n").map(String.init)
    }

    /// Lines of a slow command as the tool prints them, in batches. Cancelling the task that reads them stops the tool.
    func stream(_ args: String...) -> AsyncStream<[String]>? {
        let p = process(tool, args), pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        return AsyncStream { batches in
            batches.onTermination = { _ in if p.isRunning { p.terminate() } }
            Task.detached {
                var rest = Data()
                while case let data = pipe.fileHandleForReading.availableData, !data.isEmpty {
                    rest += data
                    guard let end = rest.lastIndex(of: UInt8(ascii: "\n")) else { continue }
                    batches.yield(String(decoding: rest[..<end], as: UTF8.self).split(separator: "\n").map(String.init))
                    rest = Data(rest[(end + 1)...])
                }
                batches.finish()
            }
        }
    }
}

@MainActor final class Model: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case clean = "Clean up", large = "Large folders", old = "Old builds", activity = "Activity"
        var id: Self { self }
    }

    @Published var tab = Tab.clean
    @Published var entries: [String: Entry] = [:]
    @Published var scanning = false
    @Published var selected: Set<String> = []
    @Published var confirming = false
    @Published var steps: [Step]?   // nil while choosing; set while cleaning and on the result screen
    @Published var finished = false
    @Published var stopping = false
    @Published var old: [Sized]?    // biggest first; nil until the Old builds tab has scanned
    @Published private(set) var tree: Tree
    @Published private(set) var largestFiles: [Node] = []
    @Published private(set) var types: [FileType] = []            // known once the home scan is complete
    @Published var problem: String?   // shown in place of the headline when a scan cannot run
    @Published var freeKB = 0
    @Published var totalKB = 0
    @Published var generation = 0   // bumped when sizes on disk may have changed; the folder lists reload on it
    @Published var apps: [AppUse] = []
    @Published var stack: [StackItem] = []
    @Published var health: Health?
    @Published var activityProblem: String?

    private(set) var shell: Shell
    let home: String
    private var order: [String] = []
    private var started = false
    private var refreshing = false
    // One run per list: switching tabs must not start a second scan while the first is still going.
    private var homeScan: Task<Void, Never>?
    private var homeMeasured = false   // `tree` is a complete scan, maybe from before the last clean
    private var oldScan: Task<Void, Never>?
    private var oldRoot = ""

    init(shell: Shell? = nil) {
        let env = ProcessInfo.processInfo.environment
        self.shell = shell ?? Shell(tool: Bundle.main.path(forResource: "mbg", ofType: nil) ?? env["MBG_TOOL"] ?? "", env: env)
        home = self.shell.env["HOME"] ?? NSHomeDirectory()
        tree = Tree(home: home)
    }

    func start() async {
        guard !started else { return }
        started = true
        // A Finder-launched app gets a bare PATH; go, npm, brew and docker are on the user's shell PATH.
        let r = await shell.run("/bin/zsh", ["-ilc", "printf '\\n__PATH__%s' \"$PATH\""])
        if let path = r.out.components(separatedBy: "__PATH__").dropFirst().last { shell.env["PATH"] = path }
        await scan()
    }

    func scan() async {
        guard !scanning else { return }
        guard FileManager.default.isExecutableFile(atPath: shell.tool), let batches = shell.stream("items") else {
            problem = "The mbg tool is missing"
            return
        }
        scanning = true
        defer { scanning = false }
        problem = nil
        diskChanged()
        for await lines in batches { lines.forEach(store) }
    }

    private func store(_ line: String) {
        guard let e = Entry(line) else { return }
        if entries[e.key] == nil { order.append(e.key) }
        entries[e.key] = e
    }

    /// Call when files were removed or a scan starts: the folder lists are measured again when next shown,
    /// and free space is read again.
    func diskChanged() {
        generation += 1
        homeScan?.cancel(); homeScan = nil
        if !homeMeasured { show([:], []) }
        oldScan?.cancel(); oldScan = nil
        do {
            let v = try URL(fileURLWithPath: home).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
            totalKB = (v.volumeTotalCapacity ?? 0) / 1024
            freeKB = Int((v.volumeAvailableCapacityForImportantUsage ?? 0) / 1024)
        } catch { problem = "Could not read disk space: \(error.localizedDescription)" }
    }

    // MARK: Rows

    /// The catalog, plus any item the app has no name for yet.
    var groups: [Group] {
        let named = Set(catalog.flatMap { $0.rows.flatMap(\.keys) })
        let extra = order.filter { !named.contains($0) }.map { Row(name: $0, keys: [$0]) }
        return extra.isEmpty ? catalog : catalog + [Group(name: "Other", desc: "Items the command-line tool also cleans.", icon: "terminal", rows: extra)]
    }

    /// "Other app caches" is the tool's user-caches without the folders that have their own row,
    /// so nothing is counted twice and ticking it leaves those folders alone.
    private func ownRows(inside row: Row) -> [Entry] {
        guard row.id == "user-caches", let dir = entries[row.id]?.paths.first else { return [] }
        return entries.values.filter { $0.key != row.id && $0.paths.allSatisfy { $0.hasPrefix(dir + "/") } }
    }

    func kb(_ row: Row) -> Int {
        max(0, (entries[row.id]?.kb ?? 0) - ownRows(inside: row).reduce(0) { $0 + $1.kb })
    }

    func commands(for row: Row) -> [String] {
        let keep = ownRows(inside: row).flatMap(\.paths)
        guard !keep.isEmpty, let dir = entries[row.id]?.paths.first else { return row.keys.compactMap { entries[$0]?.cmd } }
        let skip = keep.map { "! -path '\($0)'" }.joined(separator: " ")
        return ["find '\(dir)' -mindepth 1 -maxdepth 1 ! -name '.*' \(skip) -exec mbg rm {} +"]
    }

    /// Rows worth showing, biggest first.
    func rows(in group: Group) -> [Row] {
        group.rows.filter { kb($0) >= smallestShownKB }.sorted { kb($0) > kb($1) }
    }

    func emptyRows(in group: Group) -> [Row] {
        group.rows.filter { entries[$0.id] != nil && kb($0) < smallestShownKB }
    }

    var allRows: [Row] { groups.flatMap { rows(in: $0) } }
    var picked: [Row] { allRows.filter { selected.contains($0.id) } }
    var cleanableKB: Int { allRows.reduce(0) { $0 + kb($1) } }

    /// Set once the OneDrive logs pass the size the CLI warns about on start.
    var oneDriveLogsKB: Int? {
        entries["onedrive-logs"].flatMap { $0.kb > oneDriveWarnKB ? $0.kb : nil }
    }

    /// The largest things directly inside what a clean-up item or build folder takes up.
    func inside(_ item: Choice) async -> [Node] {
        let keep = allRows.first { $0.id == item.id }.map { Set(ownRows(inside: $0).flatMap(\.paths)) } ?? []
        var found: [Node] = []
        for path in item.paths {
            guard let batches = shell.stream("tree", path) else { return [] }
            for await lines in batches { found += lines.compactMap(Node.init).filter { $0.folder == path && !keep.contains($0.path) } }
        }
        return Array(found.sorted { $0.kb > $1.kb }.prefix(15))
    }

    /// A path as people write it, with ~ for the home folder.
    func short(_ path: String) -> String { path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path }

    func row(at path: String) -> Row? {
        allRows.first { $0.keys.contains { entries[$0]?.paths.contains(path) == true } }
    }

    // MARK: Cleaning

    func clean() async {
        steps = picked.map { Step(row: $0) }
        finished = false; stopping = false
        for i in steps!.indices {
            if stopping { steps![i].status = .skipped; continue }
            steps![i].status = .running
            let row = steps![i].row, before = kb(row)
            var failure: String?
            for cmd in commands(for: row) {
                let r = await shell.bash(cmd)
                if !r.ok { failure = r.out }
            }
            for key in row.keys { await shell.mbg("items", key).forEach(store) }
            // the size of all caches includes the ones with their own row
            if let caches = allRows.first(where: { $0.id == "user-caches" }), ownRows(inside: caches).contains(where: { row.keys.contains($0.key) }) {
                entries[caches.id]?.kb -= before - kb(row)
            }
            steps![i].status = failure.map { .failed($0) } ?? .done(max(0, before - kb(row)))
        }
        selected = []
        diskChanged()
        finished = true
    }

    // MARK: Folder lists

    /// Measures the home folder once, with everything inside it, however many views ask.
    func listFolders() async {
        let scan = homeScan ?? Task { await measureHome() }
        homeScan = scan
        await scan.value
    }

    /// The first scan shows folders as they are finished; a later one replaces the old list when it is complete.
    private func measureHome() async {
        guard let batches = shell.stream("tree", home) else { problem = "The mbg tool is missing"; return }
        var found: [String: [Node]] = [:], largest: [Node] = [], kinds: [FileType] = [], shown = Date.distantPast
        for await lines in batches {
            let new = lines.compactMap(Node.init)
            for (dir, items) in Dictionary(grouping: new, by: \.folder) { found[dir] = ((found[dir] ?? []) + items).sorted { $0.kb > $1.kb } }
            largest = Array((largest + new.filter { !$0.isDir }).sorted { $0.kb > $1.kb }.prefix(Self.largestShown))
            kinds += lines.compactMap(FileType.init)
            // twice a second: drawing the list and the map for every batch would hold up the scan itself
            if !homeMeasured && !Task.isCancelled && shown.timeIntervalSinceNow < -0.5 { show(found, largest); shown = Date() }
        }
        if Task.isCancelled { return }
        show(found, largest)
        types = kinds
        homeMeasured = true
    }

    private func show(_ found: [String: [Node]], _ largest: [Node]) {
        tree = Tree(home: home, folders: found, version: tree.version + 1)
        largestFiles = largest
    }

    static let largestShown = 1000

    /// Every build folder in `root`, whatever its age.
    func findOld(root: String) async {
        if oldScan == nil || oldRoot != root {
            oldScan?.cancel()
            if oldRoot != root { old = nil }   // the same search again keeps its list until the new one is complete
            oldRoot = root
            oldScan = Task { await searchOld(root) }
        }
        await oldScan?.value
    }

    private func searchOld(_ root: String) async {
        let first = old == nil
        var found: [Sized] = []
        if let batches = shell.stream("old", root, "0") {
            for await lines in batches {
                found = biggestFirst(found + lines.compactMap(Sized.init))
                if first && !Task.isCancelled { old = found }
            }
        }
        if !Task.isCancelled { old = found }
    }

    private func biggestFirst(_ items: [Sized]) -> [Sized] { items.sorted { $0.kb > $1.kb } }

    // MARK: Activity

    func refreshActivity() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        async let s = shell.mbg("stack"), h = shell.mbg("sys")
        stack = (await s).compactMap(StackItem.init)
        health = (await h).first.flatMap(Health.init)
    }

    /// Keeps `apps` up to date until the task that runs this is cancelled.
    func watchProcesses(every seconds: Int) async {
        guard let batches = shell.stream("procs", String(seconds)) else { activityProblem = "The mbg tool is missing"; return }
        var sample: [Proc] = []
        for await lines in batches {
            for line in lines {
                if line == "end" { apps = Self.byApp(sample); sample = [] } else if let p = Proc(line) { sample.append(p) }
            }
        }
    }

    private static func byApp(_ procs: [Proc]) -> [AppUse] {
        let open = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let icons = Dictionary(open.map { ($0.processIdentifier, $0.icon) }, uniquingKeysWith: { a, _ in a })
        return Dictionary(grouping: procs, by: \.app).map { name, procs in
            let main = procs.first { icons[$0.pid] != nil }
            let section: AppUse.Section = main != nil ? .apps : procs.allSatisfy(\.stoppable) ? .background : .system
            return AppUse(name: name, procs: procs, use: procs.reduce(Usage()) { $0 + $1.use }, section: section, icon: main.flatMap { icons[$0.pid] ?? nil })
        }
    }

    /// The one-line answer to "why is this Mac slow", worst cause first.
    var verdict: (title: String, detail: String) {
        guard let h = health else { return ("Checking this Mac…", "") }
        let detail = "\(memory(h.swapKB)) swap, load \(h.load.formatted(.number.precision(.fractionLength(1)))) on \(h.cores) cores, \(h.freePercent)% of memory free"
        if h.swapKB > h.ramKB { return ("This Mac is out of memory", detail) }
        if h.load > Double(h.cores) * overloadPerCore { return ("This Mac is overloaded", detail) }
        if freeKB < lowDiskKB { return ("The disk is almost full", detail) }
        return ("This Mac is running fine", detail)
    }

    func stop(_ items: [StackItem]) async {
        activityProblem = nil
        for item in items { await signal(item.kind, item.ref) }
        await refreshActivity()
    }

    /// Apps get a normal Quit so they can ask about unsaved work; anything else is told to terminate.
    func quit(_ app: AppUse) async {
        let running = app.procs.compactMap { NSRunningApplication(processIdentifier: $0.pid) }.filter { $0.activationPolicy == .regular }
        if running.isEmpty { return await end(app.procs) }
        activityProblem = running.allSatisfy { $0.terminate() } ? nil : "\(app.name) did not accept the request to quit."
    }

    func end(_ procs: [Proc]) async {
        activityProblem = nil
        await signal("pids", procs.map(\.id).joined(separator: " "))
    }

    private func signal(_ kind: String, _ ref: String) async {
        let r = await shell.run(shell.tool, ["stop", kind, ref])
        if !r.ok { activityProblem = r.out.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}
