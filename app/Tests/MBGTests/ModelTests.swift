import XCTest
@testable import MBG

/// Runs the real `mbg` script against a throwaway HOME, so nothing of the user's is scanned or deleted.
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
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90 * 86400)], ofItemAtPath: home + "/proj/app/node_modules")

        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // the real script behind a wrapper that counts how often a folder list is asked for
        let counter = home + "/calls", wrapper = home + "/mbg-counted"
        try "[ \"$1\" = top ] && echo x >> '\(counter)'\nexec /bin/bash '\(repo.appendingPathComponent("mbg").path)' \"$@\"\n"
            .write(toFile: wrapper, atomically: true, encoding: .utf8)
        let m = Model(shell: Shell(script: wrapper, env: ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]))
        await m.scan()

        // every item the script lists has exactly one row, and the catalog names nothing the script lacks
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

        async let a = m.top(home), b = m.top(home)
        let (first, second) = await (a, b)
        XCTAssertEqual(first.first?.path, home + "/proj")
        XCTAssertEqual(second.map(\.path), first.map(\.path))
        XCTAssertEqual(try String(contentsOfFile: counter, encoding: .utf8), "x\n", "one du per folder, however many callers")
        await m.findOld(root: home + "/proj", days: 30)
        XCTAssertEqual(m.old?.map(\.path), [home + "/proj/app/node_modules"])
    }
}
