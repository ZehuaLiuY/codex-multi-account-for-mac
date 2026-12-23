import Darwin
import XCTest
@testable import CodexAccounts

final class ProfileStorageTests: XCTestCase {
    private let fm = FileManager.default
    private let id = UUID()
    private let paths = ManagedPaths(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("CodexStorageTest-" + UUID().uuidString, isDirectory: true))

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: paths.root.path) { try fm.removeItem(at: paths.root) }
    }

    private func allocatedSize(_ file: URL) throws -> Int64 {
        var value = stat()
        guard lstat(file.path, &value) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return Int64(value.st_blocks) * 512
    }

    func testReadOnlyScanCountsHiddenBundlesWithoutFollowingLinks() async throws {
        XCTAssertEqual(ProfileStorage.refreshCount(paths: paths, id: id), 0)
        let empty = try await ProfileStorage.scan(paths: paths)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: paths.root.path))

        try paths.prepare(id)
        let helper = paths.codexHome(id).appendingPathComponent("computer-use")
        for name in [".refresh-a", ".refresh-b", "installed"] {
            let bundle = helper.appendingPathComponent(name + "/previous.app")
            try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
            try Data(count: 300).write(to: bundle.appendingPathComponent("binary"))
        }
        try Data(count: 25).write(to: helper.appendingPathComponent(".refresh-file"))
        try fm.createSymbolicLink(at: helper.appendingPathComponent(".refresh-link"), withDestinationURL: paths.root)
        try fm.createDirectory(at: paths.root.appendingPathComponent("profiles/unmanaged"), withIntermediateDirectories: true)
        XCTAssertEqual(ProfileStorage.refreshCount(paths: paths, id: id), 2)
        XCTAssertEqual(ProfileStorage.refreshDirectories(paths: paths, id: id), [".refresh-a", ".refresh-b"])
        let rows = try await ProfileStorage.scan(paths: paths)
        XCTAssertEqual(rows.map(\.id), [id])
        XCTAssertEqual(rows.first?.refreshes, 2)
        let row = try XCTUnwrap(rows.first)
        let updates = try allocatedSize(helper.appendingPathComponent(".refresh-a/previous.app/binary"))
            + allocatedSize(helper.appendingPathComponent(".refresh-b/previous.app/binary"))
        let installed = try allocatedSize(helper.appendingPathComponent("installed/previous.app/binary"))
            + allocatedSize(helper.appendingPathComponent(".refresh-file"))
        let config = try allocatedSize(paths.codexHome(id).appendingPathComponent("config.toml"))
        XCTAssertEqual(row.refreshBytes, updates)
        XCTAssertEqual(row.breakdown[.updates], updates)
        XCTAssertEqual(row.breakdown[.helper], installed)
        XCTAssertEqual(row.bytes, updates + installed + config)
    }

    func testCategoriesUseProfileRelativePathsAndAccountForEveryFileOnce() async throws {
        try paths.prepare(id)
        let groups: [(ProfileStorage.Category, [String])] = [
            (.sessions, ["codex/sessions/2026/chat.jsonl", "codex/archived_sessions/old.jsonl.zst"]),
            (.media, ["codex/generated_images/p.png", "codex/visualizations/v.html", "codex/artifacts/report"]),
            (.updates, ["codex/computer-use/.refresh-a/previous.app/Contents/binary"]),
            (.helper, ["codex/computer-use/installed/.refresh-nested/file"]),
            (.logs, ["codex/logs_2.sqlite", "codex/logs_2.sqlite-wal", "codex/logs_2.sqlite-shm",
                     "codex/log/debug.log", "codex/logs/recent"]),
            (.plugins, ["codex/plugins/index", "codex/cache/state.sqlite", "codex/.tmp/a", "codex/tmp/b"]),
            (.desktop, ["user-data/codex/sessions/chat.jsonl", "user-data/computer-use/.refresh-fake/file"]),
            (.databases, ["codex/state_5.sqlite", "codex/state_5.sqlite-wal", "codex/sqlite/db"]),
            (.other, ["codex/archive/sessions/chat.jsonl", "codex/other/logs_2.sqlite", "sessions/file"])
        ]
        var expected: [ProfileStorage.Category: Int64] = [
            .other: try allocatedSize(paths.codexHome(id).appendingPathComponent("config.toml"))
        ]
        for (index, group) in groups.enumerated() {
            let (category, names) = group
            for name in names {
                let file = paths.profile(id).appendingPathComponent(name)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 42, count: 8192 * (index + 1) + 1).write(to: file)
                expected[category, default: 0] += try allocatedSize(file)
            }
        }
        let rows = try await ProfileStorage.scan(paths: paths)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.breakdown, expected)
        XCTAssertEqual(row.bytes, expected.values.reduce(0, +))
        XCTAssertEqual(row.refreshes, 1)
        XCTAssertEqual(row.refreshBytes, expected[.updates])
    }

    func testHardLinksCountOnceAndSymlinksDoNotImportExternalData() async throws {
        try paths.prepare(id)
        let data = paths.userData(id)
        let original = data.appendingPathComponent("first")
        try Data(repeating: 7, count: 16385).write(to: original)
        try fm.linkItem(at: original, to: data.appendingPathComponent("second"))
        let outside = paths.root.appendingPathComponent("outside")
        try Data(repeating: 9, count: 65536).write(to: outside)
        try fm.createSymbolicLink(at: data.appendingPathComponent("external"), withDestinationURL: outside)
        let rows = try await ProfileStorage.scan(paths: paths)
        let row = try XCTUnwrap(rows.first)
        let unique = try allocatedSize(original)
        let config = try allocatedSize(paths.codexHome(id).appendingPathComponent("config.toml"))
        XCTAssertEqual(row.breakdown[.desktop], unique)
        XCTAssertEqual(row.bytes, unique + config)
    }

    func testLinkedOrIncompleteProfilesCannotBeMoved() async throws {
        let parent = paths.root.appendingPathComponent("profiles")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: paths.profile(id), withDestinationURL: paths.root)
        let partial = UUID()
        try fm.createDirectory(at: paths.profile(partial), withIntermediateDirectories: true)
        XCTAssertNil(ProfileStorage.refreshCount(paths: paths, id: id))
        let rows = try await ProfileStorage.scan(paths: paths)
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(rows.contains(where: \.complete))
    }

    @MainActor
    func testWriteDuringOpenFileCheckPreventsRetirement() async throws {
        try paths.prepare(id)
        let rows = try await ProfileStorage.scan(paths: paths)
        let row = try XCTUnwrap(rows.first)
        let lateFile = paths.codexHome(id).appendingPathComponent("late-write")
        do {
            try await ProfileStorage.trash(row, paths: paths, canRetire: { _ in true }, unused: { _ in
                // A short-lived writer can finish before the open-file check returns.
                do { try Data([42]).write(to: lateFile) }
                catch { XCTFail("Could not simulate a late write") }
                return true
            }, move: { _ in XCTFail("Profile gained new data while checking open files") })
            XCTFail("Outdated confirmation accepted")
        } catch StorageError.unsafeDirectory {
            XCTAssertEqual(try Data(contentsOf: lateFile), Data([42]))
        }
    }

    @MainActor
    func testMoveRechecksEligibilityAndContentsWithoutTouchingTrash() async throws {
        try paths.prepare(id)
        let rows = try await ProfileStorage.scan(paths: paths)
        let row = try XCTUnwrap(rows.first)
        var target: URL?
        try await ProfileStorage.trash(row, paths: paths, canRetire: { $0 == self.id }, unused: { _ in true }, move: { target = $0 })
        XCTAssertEqual(target, paths.profile(id))

        do {
            try await ProfileStorage.trash(row, paths: paths, canRetire: { _ in true },
                                           unused: { _ in false }, move: { _ in XCTFail("Open files") })
            XCTFail("Busy directory accepted")
        } catch { XCTAssertTrue(fm.fileExists(atPath: paths.profile(id).path)) }

        var checks = 0
        do {
            try await ProfileStorage.trash(row, paths: paths, canRetire: { _ in
                checks += 1
                return checks == 1
            }, unused: { _ in true }, move: { _ in XCTFail("Profile became active") })
            XCTFail("In-use profile accepted")
        } catch { XCTAssertEqual(checks, 2) }

        try Data(count: 10).write(to: paths.userData(id).appendingPathComponent("new-file"))
        do {
            try await ProfileStorage.trash(row, paths: paths, canRetire: { _ in true }, unused: { _ in true },
                                           move: { _ in XCTFail("Profile changed") })
            XCTFail("Stale snapshot accepted")
        } catch { XCTAssertTrue(fm.fileExists(atPath: paths.profile(id).path)) }
    }
}
