import AppKit
import Combine

/// One line of `mbg items`: a junk location the command-line tool knows how to clean.
struct Entry {
    let key: String, kb: Int, paths: [String], cmd: String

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
    let name: String, desc: String, rows: [Row]
    var id: String { name }
}

/// Plain-language names for the tool's keys. The tool stays the source of paths and commands.
let catalog = [
    Group(name: "Build caches", desc: "Rebuilt or downloaded again the next time you build.", rows: [
        Row(name: "Go build cache", keys: ["go-build"]),
        Row(name: "Xcode build data", keys: ["xcode-derived"]),
        Row(name: "Gradle", keys: ["gradle-cache"]),
        Row(name: "Go modules", keys: ["go-mod"]),
        Row(name: "npm", keys: ["npm"]),
        Row(name: "Yarn", keys: ["yarn"]),
        Row(name: "Homebrew", keys: ["brew"]),
    ]),
    Group(name: "Simulators and emulators", desc: "Phone simulators and their support files.", rows: [
        Row(name: "iOS simulators", keys: ["simulators"], note: "Only removes simulators Xcode can no longer use."),
        Row(name: "iOS device support", keys: ["ios-support"], note: "Created again when you connect a device."),
        Row(name: "Android emulators", keys: ["android-avd"], note: "Deletes every emulator you have set up.", warn: true),
        Row(name: "Claude simulator builds", keys: ["claude-sim"]),
    ]),
    Group(name: "Docker", desc: "Build cache and images that no container is using.", rows: [
        // ponytail: both keys measure the same Docker folder, so the row shows the first key's size once
        Row(name: "Docker", keys: ["docker-build", "docker-images"]),
    ]),
    Group(name: "App caches and logs", desc: "Temporary files and logs left behind by apps.", rows: [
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

struct Sized: Identifiable {
    let kb: Int, path: String
    var id: String { path }

    init(kb: Int, path: String) { self.kb = kb; self.path = path }

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 1)
        guard f.count == 2, let kb = Int(f[0]) else { return nil }
        self.init(kb: kb, path: String(f[1]))
    }
}

struct Step: Identifiable {
    enum Status: Equatable { case waiting, running, done(Int), failed(String), skipped }
    let row: Row
    var status = Status.waiting
    var id: String { row.id }
}

/// One app's processes added up (a line of `mbg procs`).
struct Proc: Identifiable {
    let kb: Int, cpu: Double, count: Int, stoppable: Bool, name: String, pids: [Int32]
    var id: String { name }

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 6, let kb = Int(f[0]), let cpu = Double(f[1]), let count = Int(f[2]) else { return nil }
        self.kb = kb; self.cpu = cpu; self.count = count; stoppable = f[3] == "1"; name = f[4]
        pids = f[5].split(separator: " ").compactMap { Int32($0) }
    }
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
    @Published private var folders: [String: [Sized]] = [:]        // what the home scan found in each folder, biggest first
    @Published private var smallFolders: [String: [Sized]] = [:]   // folders the home scan lists nothing for
    @Published var problem: String?   // shown in place of the headline when a scan cannot run
    @Published var freeKB = 0
    @Published var totalKB = 0
    @Published var generation = 0   // bumped when sizes on disk may have changed; the folder lists reload on it
    @Published var procs: [Proc] = []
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
    private var homeMeasured = false   // `folders` is a complete scan, maybe from before the last clean
    private var oldScan: Task<Void, Never>?
    private var oldQuery = ""

    init(shell: Shell? = nil) {
        let env = ProcessInfo.processInfo.environment
        self.shell = shell ?? Shell(tool: Bundle.main.path(forResource: "mbg", ofType: nil) ?? env["MBG_TOOL"] ?? "", env: env)
        home = self.shell.env["HOME"] ?? NSHomeDirectory()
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
        if !homeMeasured { folders = [:] }
        smallFolders = [:]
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
        return extra.isEmpty ? catalog : catalog + [Group(name: "Other", desc: "Items the command-line tool also cleans.", rows: extra)]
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
            steps![i].status = failure.map { .failed($0) } ?? .done(max(0, before - kb(row)))
        }
        selected = []
        diskChanged()
        finished = true
    }

    // MARK: Folder lists

    /// What is in a folder, biggest first, as far as it has been measured.
    func inside(_ dir: String) -> [Sized] { folders[dir] ?? smallFolders[dir] ?? [] }

    /// Makes sure `inside(dir)` is filled in. The home folder is measured once, with everything inside it,
    /// so a folder that is already listed opens without waiting.
    func open(_ dir: String) async {
        let scan = homeScan ?? Task { await measureHome() }
        homeScan = scan
        if homeMeasured || folderKB(dir) == nil { await scan.value }
        guard folders[dir] == nil, smallFolders[dir] == nil, !Task.isCancelled else { return }
        // nothing in it is big enough for the home scan to list, so it is quick to read by itself
        let now = generation, small = biggestFirst((await shell.mbg("top", dir)).compactMap(Sized.init))
        if now == generation { smallFolders[dir] = small }
    }

    /// The first scan shows folders as they are finished; a later one replaces the old list when it is complete.
    private func measureHome() async {
        guard let batches = shell.stream("tree", home) else { return }
        var found: [String: [Sized]] = [:]
        for await lines in batches {
            let new = Dictionary(grouping: lines.compactMap(Sized.init)) { ($0.path as NSString).deletingLastPathComponent }
            for (dir, items) in new { found[dir] = biggestFirst((found[dir] ?? []) + items) }
            if !homeMeasured && !Task.isCancelled { folders = found }
        }
        if Task.isCancelled { return }
        folders = found
        homeMeasured = true
    }

    /// Size of a folder inside home, once it has been measured.
    func folderKB(_ dir: String) -> Int? {
        folders[(dir as NSString).deletingLastPathComponent]?.first { $0.path == dir }?.kb
    }

    func findOld(root: String, days: Int) async {
        let query = "\(root)|\(days)"
        if oldScan == nil || oldQuery != query {
            oldScan?.cancel()
            if oldQuery != query { old = nil }   // the same search again keeps its list until the new one is complete
            oldQuery = query
            oldScan = Task { await searchOld(root, days) }
        }
        await oldScan?.value
    }

    private func searchOld(_ root: String, _ days: Int) async {
        let first = old == nil
        var found: [Sized] = []
        if let batches = shell.stream("old", root, String(days)) {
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
        async let p = shell.mbg("procs"), s = shell.mbg("stack"), h = shell.mbg("sys")
        procs = (await p).compactMap(Proc.init)
        stack = (await s).compactMap(StackItem.init)
        health = (await h).first.flatMap(Health.init)
    }

    /// The one-line answer to "why is this Mac slow", worst cause first.
    var verdict: (title: String, detail: String) {
        guard let h = health else { return ("Checking this Mac…", "") }
        let detail = "\(size(h.swapKB)) swap, load \(h.load.formatted(.number.precision(.fractionLength(1)))) on \(h.cores) cores, \(h.freePercent)% of memory free"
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
    func quit(_ proc: Proc) async {
        activityProblem = nil
        let apps = proc.pids.compactMap { NSRunningApplication(processIdentifier: $0) }.filter { $0.activationPolicy == .regular }
        if apps.isEmpty { await signal("pids", proc.pids.map(String.init).joined(separator: " ")) }
        if !apps.filter({ !$0.terminate() }).isEmpty { activityProblem = "\(proc.name) did not accept the request to quit." }
        await refreshActivity()
    }

    private func signal(_ kind: String, _ ref: String) async {
        let r = await shell.run(shell.tool, ["stop", kind, ref])
        if !r.ok { activityProblem = r.out.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}
