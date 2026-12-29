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
        try "#!/bin/bash\ncase \"$1\" in top|tree) echo \"$1\" >> '\(counter)' ;; esac\nexec '\(repo.appendingPathComponent("target/release/mbg").path)' \"$@\"\n"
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

        // one scan of home, however many views ask, and it covers the folders inside
        async let a: Void = m.open(home), b: Void = m.open(home)
        _ = await (a, b)
        XCTAssertEqual(m.inside(home).first?.path, home + "/proj")
        await m.open(home + "/proj/app")
        XCTAssertEqual(m.inside(home + "/proj/app").map(\.path), [home + "/proj/app/node_modules"])
        XCTAssertEqual(m.folderKB(home + "/proj/app"), m.folderKB(home + "/proj"))
        XCTAssertEqual(try String(contentsOfFile: counter, encoding: .utf8), "tree\n")

        // a folder with only small things in it is read by itself
        await m.open(home + "/small")
        XCTAssertEqual(m.inside(home + "/small").map(\.path), [home + "/small/b", home + "/small/a"])
        XCTAssertEqual(try String(contentsOfFile: counter, encoding: .utf8), "tree\ntop\n")

        await m.findOld(root: home + "/proj", days: 30)
        XCTAssertEqual(m.old?.map(\.path), [home + "/proj/app/node_modules"])
    }

    /// A scan nobody needs any more must not keep reading the disk.
    func testNewGenerationStopsTheRunningScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mbg-stop-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "#!/bin/bash\nprintf '2048\\t%s/a\\n' \"$2\"\necho $$ > \"$2/pid\"\nexec sleep 30\n".write(toFile: dir + "/mbg", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/mbg")
        let m = Model(shell: Shell(tool: dir + "/mbg", env: ["HOME": dir, "PATH": "/usr/bin:/bin"]))
        let view = Task { await m.open(dir) }
        for _ in 0..<100 where m.inside(dir).isEmpty { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(m.inside(dir).map(\.path), [dir + "/a"], "rows show while the scan is still running")
        let pid = try XCTUnwrap(Int32(String(contentsOfFile: dir + "/pid", encoding: .utf8).trimmingCharacters(in: .newlines)))
        XCTAssertEqual(kill(pid, 0), 0)

        m.diskChanged()
        for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "the tool was stopped")
        XCTAssertTrue(m.inside(dir).isEmpty, "half a scan is not kept")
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

        await m.refreshActivity()
        XCTAssertGreaterThan(try XCTUnwrap(m.health).ramKB, 0)
        XCTAssertEqual(m.procs.map(\.kb), m.procs.map(\.kb).sorted(by: >))
        XCTAssertEqual(m.procs.count, 15)
        XCTAssertTrue(m.procs.allSatisfy { $0.kb > 0 && $0.pids.count == $0.count })

        let item = try XCTUnwrap(m.stack.first { $0.kind == "port" && $0.name.hasSuffix(":\(port)") }, "listener not listed: \(m.stack.map(\.name))")
        await m.stop([item])
        listener.waitUntilExit()
        XCTAssertNil(m.activityProblem)
        XCTAssertFalse(m.stack.contains { $0.id == item.id })
    }
}
