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
        let rows = try await ProfileStorage.scan(paths: paths)
        XCTAssertEqual(rows.map(\.id), [id])
        XCTAssertEqual(rows.first?.refreshes, 2)
        XCTAssertEqual(rows.first?.refreshBytes, 600)
        let config = try Data(contentsOf: paths.codexHome(id).appendingPathComponent("config.toml"))
        XCTAssertEqual(rows.first?.bytes, 925 + Int64(config.count))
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
