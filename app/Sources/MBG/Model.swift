import Combine
import Foundation

/// One line of `mbg items`: a junk location the command-line tool knows how to clean.
struct Entry {
    let key: String, kb: Int, paths: [String], cmd: String

    init?(_ line: String) {
        let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, let kb = Int(f[1]) else { return nil }
        key = f[0]; self.kb = kb; paths = f[2].components(separatedBy: ";"); cmd = f[3]
    }
}

/// What the app shows for one or more script items.
struct Row: Identifiable {
    let name: String, keys: [String]
    var note = "", warn = false
    var id: String { keys[0] }
}

struct Group: Identifiable {
    let name: String, desc: String, rows: [Row]
    var id: String { name }
}

/// Plain-language names for the script's keys. The script stays the source of paths and commands.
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

struct Sized: Identifiable {
    let kb: Int, path: String
    var id: String { path }
}

struct Step: Identifiable {
    enum Status: Equatable { case waiting, running, done(Int), failed(String), skipped }
    let row: Row
    var status = Status.waiting
    var id: String { row.id }
}

/// Runs the bundled `mbg` script and the clean commands it lists.
struct Shell: Sendable {
    let script: String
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

    func bash(_ cmd: String) async -> (ok: Bool, out: String) { await run("/bin/bash", ["-c", cmd]) }

    func mbg(_ args: String...) async -> [String] {
        await run("/bin/bash", [script] + args).out.split(separator: "\n").map(String.init)
    }

    /// Lines of `mbg items` as the script prints them, so sizes appear one by one.
    func items() -> AsyncLineSequence<FileHandle.AsyncBytes>? {
        let p = process("/bin/bash", [script, "items"]), pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        return pipe.fileHandleForReading.bytes.lines
    }
}

@MainActor final class Model: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case clean = "Clean up", large = "Large folders", old = "Old builds"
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
    @Published var old: [Sized]?    // nil until the Old builds tab has scanned
    @Published var problem: String?   // shown in place of the headline when a scan cannot run
    @Published var freeKB = 0
    @Published var totalKB = 0
    @Published var generation = 0   // bumped when sizes on disk may have changed; the folder lists reload on it

    private(set) var shell: Shell
    let home: String
    private var order: [String] = []
    private var started = false
    // One run per folder list: switching tabs must not start a second du while the first is still going.
    // ponytail: a superseded du is left to finish; keep its Process and kill it if rescans ever pile up
    private var tops: [String: Task<[Sized], Never>] = [:]
    private var oldTask: (query: String, task: Task<[Sized], Never>)?

    init(shell: Shell? = nil) {
        let env = ProcessInfo.processInfo.environment
        self.shell = shell ?? Shell(script: Bundle.main.path(forResource: "mbg", ofType: nil) ?? env["MBG_SCRIPT"] ?? "", env: env)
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
        guard FileManager.default.fileExists(atPath: shell.script), let lines = shell.items() else {
            problem = "The mbg script is missing"
            return
        }
        scanning = true
        defer { scanning = false }
        problem = nil
        diskChanged()
        do { for try await line in lines { store(line) } } catch { problem = "The scan stopped: \(error.localizedDescription)" }
    }

    private func store(_ line: String) {
        guard let e = Entry(line) else { return }
        if entries[e.key] == nil { order.append(e.key) }
        entries[e.key] = e
    }

    /// Call when files were removed or a scan starts: forgets the folder lists and re-reads free space.
    func diskChanged() {
        generation += 1
        tops = [:]; oldTask = nil
        do {
            let v = try URL(fileURLWithPath: home).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
            totalKB = (v.volumeTotalCapacity ?? 0) / 1024
            freeKB = Int((v.volumeAvailableCapacityForImportantUsage ?? 0) / 1024)
        } catch { problem = "Could not read disk space: \(error.localizedDescription)" }
    }

    // MARK: Rows

    /// The catalog, plus any script item the app has no name for yet.
    var groups: [Group] {
        let named = Set(catalog.flatMap { $0.rows.flatMap(\.keys) })
        let extra = order.filter { !named.contains($0) }.map { Row(name: $0, keys: [$0]) }
        return extra.isEmpty ? catalog : catalog + [Group(name: "Other", desc: "Items the command-line tool also cleans.", rows: extra)]
    }

    /// "Other app caches" is the script's user-caches without the folders that have their own row,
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
        return ["find '\(dir)' -mindepth 1 -maxdepth 1 ! -name '.*' \(skip) -exec rm -rf {} +"]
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

    func top(_ dir: String) async -> [Sized] {
        let task = tops[dir] ?? Task { sized(await shell.mbg("top", dir)) }
        tops[dir] = task
        return await task.value
    }

    func findOld(root: String, days: Int) async {
        let query = "\(root)|\(days)"
        let task = oldTask?.query == query ? oldTask!.task : Task { sized(await shell.mbg("old", root, String(days))) }
        oldTask = (query, task)
        let found = await task.value
        if oldTask?.task == task { old = found }   // a newer search wins
    }

    private func sized(_ lines: [String]) -> [Sized] {
        lines.compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 1)
            guard f.count == 2, let kb = Int(f[0]) else { return nil }
            return Sized(kb: kb, path: String(f[1]))
        }
    }
}
