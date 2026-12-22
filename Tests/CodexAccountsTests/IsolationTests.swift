import Darwin
import XCTest
@testable import CodexAccounts

final class IsolationTests: XCTestCase {
    private var root: URL!
    private var paths: ManagedPaths!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CodexAccountsTests-" + UUID().uuidString)
        paths = ManagedPaths(root: root)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testProfilesHaveIndependentCredentialAndDesktopDirectories() throws {
        let first = UUID(), second = UUID()
        try paths.prepare(first)
        try paths.prepare(second)
        let fakeAuth = paths.codexHome(first).appendingPathComponent("auth.json")
        try Data("test-only-placeholder".utf8).write(to: fakeAuth)
        XCTAssertNotEqual(paths.codexHome(first), paths.codexHome(second))
        XCTAssertNotEqual(paths.userData(first), paths.userData(second))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.codexHome(second).appendingPathComponent("auth.json").path))
        let config = try String(contentsOf: paths.codexHome(second).appendingPathComponent("config.toml"))
        XCTAssertEqual(config, "cli_auth_credentials_store = \"file\"\n")
    }

    func testPreparePreservesExistingConfiguration() throws {
        let id = UUID()
        try paths.prepare(id)
        let config = paths.codexHome(id).appendingPathComponent("config.toml")
        let custom = "cli_auth_credentials_store = \"file\"\nmodel = \"custom-model\"\n"
        try custom.write(to: config, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: config.path)
        try paths.prepare(id)
        XCTAssertEqual(try String(contentsOf: config), custom)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int, 0o400)
    }

    func testRepeatedPrepareLeavesAllManagedMetadataAloneAndRepairsInsecureDirectory() throws {
        let id = UUID()
        try paths.prepare(id)
        let directories = [root!, root.appendingPathComponent("profiles"), paths.profile(id),
                           paths.codexHome(id), paths.userData(id)]
        let files = directories + [paths.codexHome(id).appendingPathComponent("config.toml")]
        func metadata(_ url: URL) throws -> [Int] {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw StorageError.unsafeDirectory }
            return [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
        let before = try files.map(metadata)
        try paths.prepare(id)
        XCTAssertEqual(try files.map(metadata), before)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.userData(id).path)
        try paths.prepare(id)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: paths.userData(id).path)[.posixPermissions] as? Int, 0o700)
    }

    func testExistingAndDanglingConfigurationLinksAreRejectedWithoutTouchingTargets() throws {
        let fm = FileManager.default
        for exists in [false, true] {
            let id = UUID()
            try fm.createDirectory(at: paths.codexHome(id), withIntermediateDirectories: true)
            let config = paths.codexHome(id).appendingPathComponent("config.toml")
            let target = root.appendingPathComponent("unmanaged-\(id)")
            if exists { try Data("preserve".utf8).write(to: target) }
            try fm.createSymbolicLink(at: config, withDestinationURL: target)
            XCTAssertThrowsError(try paths.prepare(id))
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: config.path), target.path)
            if exists { XCTAssertEqual(try Data(contentsOf: target), Data("preserve".utf8)) }
            else { XCTAssertFalse(fm.fileExists(atPath: target.path)) }
        }
    }

    func testSymlinksCannotRedirectEitherManagedSubdirectory() throws {
        let fm = FileManager.default
        for name in ["codex", "user-data"] {
            let id = UUID()
            try fm.createDirectory(at: paths.profile(id), withIntermediateDirectories: true)
            let target = root.appendingPathComponent("outside-\(name)")
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            try fm.createSymbolicLink(at: paths.profile(id).appendingPathComponent(name), withDestinationURL: target)
            XCTAssertThrowsError(try paths.prepare(id))
            XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o755)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
        }
    }

    func testProfileNamesCannotChangeStoragePaths() throws {
        let account = Account(name: "../../Other Profile")
        _ = try account.validated()
        XCTAssertEqual(paths.profile(account.id).lastPathComponent, account.id.uuidString.lowercased())
        XCTAssertEqual(paths.profile(account.id).deletingLastPathComponent().lastPathComponent, "profiles")
    }

    func testManagedDirectoriesAndConfigurationUsePrivatePermissions() throws {
        let id = UUID()
        try paths.prepare(id)
        for url in [root!, paths.profile(id), paths.codexHome(id), paths.userData(id)] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o700)
        }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: paths.codexHome(id).appendingPathComponent("config.toml").path)[.posixPermissions] as? Int, 0o600)
    }

    func testSymbolicLinkCannotRedirectAProfile() throws {
        let id = UUID()
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let profiles = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.profile(id), withDestinationURL: outside)
        XCTAssertThrowsError(try paths.prepare(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("codex").path))
    }

    func testLaunchUsesIsolatedPathsAndDoesNotInheritCredentialsOrSessionIPC() {
        let id = UUID()
        let plan = LaunchPlan(accountID: id, paths: paths)
        XCTAssertEqual(plan.arguments, ["--user-data-dir=" + paths.userData(id).path])
        XCTAssertEqual(Set(plan.environment.keys), Set(["CODEX_HOME", "CODEX_ELECTRON_USER_DATA_PATH"]))
        XCTAssertEqual(plan.environment["CODEX_HOME"], paths.codexHome(id).path)
        XCTAssertEqual(plan.environment["CODEX_ELECTRON_USER_DATA_PATH"], paths.userData(id).path)
        for key in ["CODEX_ACCESS_TOKEN", "CODEX_SQLITE_HOME", "CODEX_APP_TOOLS_PIPE_PATH", "OPENAI_API_KEY",
                    "NODE_OPTIONS", "ELECTRON_RUN_AS_NODE", "PATH", "HOME", "LANG"] {
            XCTAssertNil(plan.environment[key])
        }
    }
}
