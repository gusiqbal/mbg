import XCTest
@testable import MBG

/// Runs the real `mbg` binary (cargo build --release) against a throwaway HOME, so nothing of the user's is scanned or deleted.
@MainActor final class ModelTests: XCTestCase {
    func testScanCleanAndFolderLists() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("mbg-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: home) }
        func file(_ rel: String, mb: Int) throws {
            let url = URL(fileURLWithPath: home).appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: mb << 20).write(to: url)
        }
        try file("Library/Caches/go-build/f", mb: 2)
        try file("Library/Caches/SomeApp/f", mb: 3)
        try file("proj/app/node_modules/f", mb: 12)
        try file("small/a", mb: 0)
        try Data(count: 20_000).write(to: URL(fileURLWithPath: home + "/small/b"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90 * 86400)], ofItemAtPath: home + "/proj/app/node_modules")

        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // the real tool behind a wrapper that counts how often a folder list is asked for
        let counter = home + "/calls", wrapper = home + "/tool/mbg"
        try fm.createDirectory(atPath: home + "/tool", withIntermediateDirectories: true)
        try "#!/bin/bash\ncase \"$1\" in tree) echo \"$1\" >> '\(counter)' ;; esac\nexec '\(repo.appendingPathComponent("target/release/mbg").path)' \"$@\"\n"
            .write(toFile: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
        let m = Model(shell: Shell(tool: wrapper, env: ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]))
        await m.scan()

        // every item the tool lists has exactly one row, and the catalog names nothing the tool lacks
        let keys = m.groups.flatMap { $0.rows.flatMap(\.keys) }
        XCTAssertEqual(Set(keys), Set(m.entries.keys))
        XCTAssertEqual(keys.count, Set(keys).count)

        // "Other app caches" leaves out the folders that have their own row
        let other = try XCTUnwrap(m.allRows.first { $0.id == "user-caches" })
        XCTAssertEqual(m.kb(other), 3 << 10, accuracy: 64)

        m.selected = [other.id]
        await m.clean()
        XCTAssertFalse(fm.fileExists(atPath: home + "/Library/Caches/SomeApp"))
        XCTAssertTrue(fm.fileExists(atPath: home + "/Library/Caches/go-build/f"))
        guard case .done(let freed)? = m.steps?.first?.status else { return XCTFail("clean did not finish: \(String(describing: m.steps))") }
        XCTAssertEqual(freed, 3 << 10, accuracy: 64)

        // what a cache with its own row took up is gone, not moved to "Other app caches"
        m.selected = ["go-build"]
        await m.clean()
        XCTAssertFalse(fm.fileExists(atPath: home + "/Library/Caches/go-build/f"))
        XCTAssertEqual(m.kb(other), 0, accuracy: 64)

        // one scan of home, however many views ask, and it covers the folders inside
        async let a: Void = m.listFolders(), b: Void = m.listFolders()
        _ = await (a, b)
        XCTAssertEqual(try String(contentsOfFile: counter, encoding: .utf8), "tree\n")
        let bySize = [KeyPathComparator(\Node.kb, order: .reverse)]
        XCTAssertEqual(m.tree.rows(open: [], order: bySize).first?.path, home + "/proj")
        XCTAssertEqual(m.largestFiles.map(\.path).first, home + "/proj/app/node_modules/f")
        XCTAssertEqual(m.types.first?.ext, "", "the big files here have no extension")

        // open folders show what is in them, one step to the right; what is under 1 MB shares one line
        let open: Set = [home + "/proj", home + "/proj/app", home + "/small"]
        let rows = m.tree.rows(open: open, order: [KeyPathComparator(\Node.path)]).filter { $0.path.hasPrefix(home + "/proj") || $0.path.hasPrefix(home + "/small") }
        XCTAssertEqual(rows.map { String($0.path.dropFirst(home.count)) }, ["/proj", "/proj/app", "/proj/app/node_modules", "/small", "/small/"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 0, 1])
        XCTAssertEqual(rows.map(\.files), [1, 1, 1, 2, 2])
        XCTAssertEqual(rows[1].share, 1, accuracy: 0.01)
        XCTAssertTrue(rows[4].isRest && rows[4].kb == rows[3].kb)

        // the map gives everything an area in proportion to its size
        let map = Layout(m.tree, size: CGSize(width: 400, height: 300))
        let area = map.blocks.reduce(0) { $0 + $1.rect.width * $1.rect.height }
        XCTAssertEqual(area, 400 * 300, accuracy: 400 * 300 * 0.05)
        let app = try XCTUnwrap(map.area(of: home + "/proj/app")), file = try XCTUnwrap(m.tree.node(at: home + "/proj/app"))
        XCTAssertEqual(app.width * app.height / (400 * 300), Double(file.kb) / Double(m.tree.homeNode.kb), accuracy: 0.05)

        await m.findOld(root: home + "/proj")
        let build = try XCTUnwrap(m.old?.first)
        XCTAssertEqual(m.old?.map(\.path), [home + "/proj/app/node_modules"])
        XCTAssertEqual(build.changed.timeIntervalSinceNow, -90 * 86400, accuracy: 60)
        XCTAssertEqual(OldView.byAge([10, 0, 45, 8, 400].map { Sized(kb: 1, path: "\($0)", changed: Date(timeIntervalSinceNow: -$0 * 86400)) }).map { $1.map(\.path) }, [["400.0"], ["45.0"], ["10.0", "8.0"], ["0.0"]])
        let inside = await m.inside(Choice(id: build.path, name: "", note: "", kb: build.kb, paths: [build.path], removal: ""))
        XCTAssertEqual(inside.map(\.name), ["f"])
    }

    /// A scan nobody needs any more must not keep reading the disk.
    func testNewGenerationStopsTheRunningScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mbg-stop-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "#!/bin/bash\nprintf '2048\\t2048\\t1\\t0\\t0\\t%s/a\\n' \"$2\"\necho $$ > \"$2/pid\"\nexec sleep 30\n".write(toFile: dir + "/mbg", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/mbg")
        let m = Model(shell: Shell(tool: dir + "/mbg", env: ["HOME": dir, "PATH": "/usr/bin:/bin"]))
        let view = Task { await m.listFolders() }
        for _ in 0..<100 where m.tree.homeNode.files == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(m.tree.folders[dir]?.map(\.path), [dir + "/a"], "rows show while the scan is still running")
        let pid = try XCTUnwrap(Int32(String(contentsOfFile: dir + "/pid", encoding: .utf8).trimmingCharacters(in: .newlines)))
        XCTAssertEqual(kill(pid, 0), 0)

        m.diskChanged()
        for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "the tool was stopped")
        XCTAssertTrue(m.tree.homeNode.files == 0, "half a scan is not kept")
        view.cancel()
    }

    /// Reads the real process list (read-only) and stops only a listener this test started itself.
    func testActivityListsAndStopsAListener() async throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let m = Model(shell: Shell(tool: repo.appendingPathComponent("target/release/mbg").path, env: ProcessInfo.processInfo.environment))
        let port = 49152 + Int(ProcessInfo.processInfo.processIdentifier) % 10000
        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        listener.arguments = ["-l", "127.0.0.1", String(port)]
        try listener.run()
        defer { if listener.isRunning { listener.terminate() } }
        try await Task.sleep(nanoseconds: 300_000_000)

        let watch = Task { await m.watchProcesses(every: 1) }
        await m.refreshActivity()
        XCTAssertGreaterThan(try XCTUnwrap(m.health).ramKB, 0)
        for _ in 0..<100 where m.apps.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        let nc = try XCTUnwrap(m.apps.first { $0.name == "nc" })
        XCTAssertTrue(nc.procs.contains { $0.pid == listener.processIdentifier })
        XCTAssertFalse(nc.stoppable, "it runs from /usr/bin, which counts as part of macOS")
        XCTAssertEqual(nc.section, .system)
        XCTAssertEqual(Set(m.apps.map(\.name)).count, m.apps.count)
        XCTAssertTrue(m.apps.allSatisfy { $0.use.kb == $0.procs.reduce(0) { $0 + $1.use.kb } })

        let item = try XCTUnwrap(m.stack.first { $0.kind == "port" && $0.name.hasSuffix(":\(port)") }, "listener not listed: \(m.stack.map(\.name))")
        await m.stop([item])
        listener.waitUntilExit()
        XCTAssertNil(m.activityProblem)
        XCTAssertFalse(m.stack.contains { $0.id == item.id })
        for _ in 0..<100 where m.apps.flatMap(\.procs).contains(where: { $0.pid == listener.processIdentifier }) { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(m.apps.flatMap(\.procs).contains { $0.pid == listener.processIdentifier }, "the list follows what is running")
        watch.cancel()
    }

    /// Ends a process this test started itself, the way the End task button does.
    func testEndsOneProcess() async throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let m = Model(shell: Shell(tool: repo.appendingPathComponent("target/release/mbg").path, env: ProcessInfo.processInfo.environment))
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["30"]
        try sleeper.run()
        await m.end([try XCTUnwrap(Proc("\(sleeper.processIdentifier)\t1\t0\t0\t0\t1\tsleep\tsleep"))])
        sleeper.waitUntilExit()
        XCTAssertNil(m.activityProblem)
        XCTAssertEqual(sleeper.terminationReason, .uncaughtSignal)
    }

    func testSamplesTheWholeMac() async throws {
        let a = Counters.now()
        try await Task.sleep(nanoseconds: 300_000_000)
        let b = Counters.now(), s = Sample(a, b)
        XCTAssertTrue((0...1).contains(s.cpu) && s.cpu > 0, "\(s.cpu)")
        XCTAssertTrue(s.memory.used > 1 << 30 && s.memory.used < Int(ProcessInfo.processInfo.physicalMemory), "\(s.memory)")
        XCTAssertGreaterThan(b.read, 0)
        XCTAssertFalse(b.net.isEmpty)
        // counters of 32 bits start again at 0
        var before = Counters(), after = Counters()
        before.net = ["en0": (UInt32.max - 99, 0)]; after.net = ["en0": (900, 0)]; after.at = before.at.addingTimeInterval(1)
        XCTAssertEqual(Sample(before, after).received, 1000)
    }

    func testSquarifyKeepsAreas() {
        let sizes = [600.0, 300, 60, 30, 6, 4], rects = squarify(sizes, in: CGRect(x: 10, y: 10, width: 50, height: 20))
        for (size, r) in zip(sizes, rects) { XCTAssertEqual(r.width * r.height, size, accuracy: 0.001) }
        for (i, a) in rects.enumerated() { for b in rects[..<i] { XCTAssertLessThan(a.intersection(b).width * a.intersection(b).height, 0.001) } }
    }
}
