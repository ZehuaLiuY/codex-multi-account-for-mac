import Darwin
import XCTest
@testable import CodexAccounts

final class AccountStoreTests: XCTestCase {
    private var root: URL!
    private var repository: AccountRepository!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CodexAccountsStoreTests-" + UUID().uuidString)
        repository = AccountRepository(paths: ManagedPaths(root: root.appendingPathComponent("managed")))
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testUnsignedBundleWithMatchingIdentifierIsNotTrusted() async throws {
        let fixture = try makeFixture()
        XCTAssertNoThrow(try DesktopApp(url: fixture))
        let trusted = await ClientSignature.accepts(bundle: fixture)
        XCTAssertFalse(trusted)
        XCTAssertFalse(ClientSignature.accepts(pid: getpid()))
    }

    @MainActor
    func testAddingAccountLaunchesItsOwnProfileAndPersistsWindow() async throws {
        let app = try makeFixture()
        try repository.save(StoredState(customAppPath: app.path))
        let fixture = FixtureRunner()
        defer { fixture.stop() }
        let store = AccountStore(paths: repository.paths, launcher: AppLauncher(opener: fixture.open))
        store.showEditor = true
        store.page = .activity
        store.filter = .running
        store.search = "unrelated account"
        let account = Account(name: "  New account  ")

        XCTAssertTrue(store.save(account))
        XCTAssertFalse(store.showEditor)
        XCTAssertEqual(store.page, .accounts)
        XCTAssertEqual(store.filter, .all)
        XCTAssertTrue(store.search.isEmpty)
        XCTAssertEqual(store.visibleAccounts.map(\.id), [account.id])
        XCTAssertTrue(store.launchingIDs.contains(account.id))
        XCTAssertTrue(store.open(account))
        for _ in 0..<100 where !store.launchingIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fixture.children.count, 1)
        XCTAssertEqual(store.runningIDs, [account.id])
        XCTAssertTrue(store.launchingIDs.isEmpty)
        XCTAssertNil(store.errorMessage)

        let state = try repository.load()
        XCTAssertEqual(state.accounts.count, 1)
        XCTAssertEqual(state.accounts[0].name, "New account")
        XCTAssertNotNil(state.accounts[0].lastOpenedAt)
        XCTAssertEqual(state.activities.map(\.message), [ActivityAction.opened.rawValue, ActivityAction.added.rawValue])
        XCTAssertEqual(state.sessions.map(\.accountID), [account.id])
        let session = try XCTUnwrap(state.sessions.first)
        XCTAssertTrue(session.process.isCurrent)

        let observed = repository.paths.codexHome(account.id).appendingPathComponent("launch-observed.txt")
        for _ in 0..<40 {
            if FileManager.default.fileExists(atPath: observed.path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let environment = try String(contentsOf: observed).split(separator: "\n").map(String.init)
        XCTAssertEqual(environment, [repository.paths.codexHome(account.id).path,
                                     repository.paths.userData(account.id).path,
                                     "--user-data-dir=" + repository.paths.userData(account.id).path])
        let saved = try Data(contentsOf: repository.paths.stateFile)
        XCTAssertTrue(store.open(account))
        store.reconcileWindows()
        XCTAssertEqual(try Data(contentsOf: repository.paths.stateFile), saved)
        XCTAssertEqual(fixture.children.count, 1)
        fixture.stop()
        store.reconcileWindows()
        store.reconcileWindows()
        XCTAssertTrue(store.runningIDs.isEmpty)
        let closed = try repository.load()
        XCTAssertEqual(closed.activities.filter { $0.message == ActivityAction.closed.rawValue }.count, 1)
        XCTAssertTrue(closed.sessions.isEmpty)
    }

    @MainActor
    func testImmediateReopenRecordsPreviousExitExactlyOnce() async throws {
        let app = try makeFixture()
        try repository.save(StoredState(customAppPath: app.path))
        let fixture = FixtureRunner()
        defer { fixture.stop() }
        let store = AccountStore(paths: repository.paths, launcher: AppLauncher(opener: fixture.open))
        let account = Account(name: "Fast reopen")
        XCTAssertTrue(store.save(account))
        try await waitForLaunch(store)
        fixture.stop()
        // Reopen before the three-second monitor has observed the first exit.
        XCTAssertTrue(store.runningIDs.contains(account.id))
        XCTAssertTrue(store.open(account))
        try await waitForLaunch(store)
        store.reconcileWindows()
        XCTAssertTrue(store.open(account))
        XCTAssertEqual(fixture.children.count, 2)
        let state = try repository.load()
        XCTAssertEqual(state.activities.reversed().map(\.message),
                       ["activity.added", "activity.opened", "activity.closed", "activity.opened"])
        let reopened = try XCTUnwrap(fixture.children.last)
        XCTAssertEqual(state.sessions.map(\.process.pid), [reopened.processIdentifier])
    }

    @MainActor
    func testRefreshWarningTracksLateReplacementsAndClearsAfterCleanup() async throws {
        let app = try makeFixture()
        let account = Account(name: "Updates")
        let paths = repository.paths
        try paths.prepare(account.id)
        let helper = paths.codexHome(account.id).appendingPathComponent("computer-use")
        let old = helper.appendingPathComponent(".refresh-old")
        let transient = helper.appendingPathComponent(".refresh-transient")
        let replacement = helper.appendingPathComponent(".refresh-new")
        let fm = FileManager.default
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try repository.save(StoredState(accounts: [account], customAppPath: app.path))
        let fixture = FixtureRunner()
        defer { fixture.stop() }
        let store = AccountStore(paths: paths, launcher: AppLauncher(opener: fixture.open))
        XCTAssertTrue(store.open(account))
        try await waitForLaunch(store)
        let start = ContinuousClock.now
        let state = try Data(contentsOf: paths.stateFile)
        store.reconcileWindows(now: start + .seconds(26))
        XCTAssertTrue(store.refreshWarnings.isEmpty)
        // The count stays at one, but the directory changes after the initial checks.
        try fm.moveItem(at: old, to: transient)
        store.reconcileWindows(now: start + .seconds(90))
        try fm.moveItem(at: transient, to: replacement)
        store.reconcileWindows(now: start + .seconds(101))
        XCTAssertTrue(store.refreshWarnings.isEmpty)
        store.reconcileWindows(now: start + .seconds(105))
        XCTAssertTrue(store.refreshWarnings.isEmpty)
        store.reconcileWindows(now: start + .seconds(112))
        XCTAssertEqual(store.refreshWarnings, [account.id])
        try fm.removeItem(at: replacement)
        store.reconcileWindows(now: start + .seconds(123))
        XCTAssertTrue(store.refreshWarnings.isEmpty)
        XCTAssertEqual(try Data(contentsOf: paths.stateFile), state)

        try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
        store.reconcileWindows(now: start + .seconds(184))
        store.reconcileWindows(now: start + .seconds(195))
        XCTAssertEqual(store.refreshWarnings, [account.id])
        fixture.stop()
        store.reconcileWindows(now: start + .seconds(196))
        XCTAssertTrue(store.refreshWarnings.isEmpty)
    }

    @MainActor
    private func waitForLaunch(_ store: AccountStore) async throws {
        for _ in 0..<100 where !store.launchingIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(store.launchingIDs.isEmpty)
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testAsynchronousLaunchFailureKeepsAccountAndProfile() async throws {
        let app = try makeFixture()
        try repository.save(StoredState(customAppPath: app.path))
        let launcher = AppLauncher(opener: { _, _ in throw LaunchError.exitedEarly })
        let store = AccountStore(paths: repository.paths, launcher: launcher)
        let account = Account(name: "Retry")
        XCTAssertTrue(store.save(account))
        store.remove(account)
        for _ in 0..<100 where !store.launchingIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.runningIDs.isEmpty)
        XCTAssertTrue(store.launchingIDs.isEmpty)
        XCTAssertNotNil(store.errorMessage)
        let state = try repository.load()
        XCTAssertEqual(state.accounts, [account])
        XCTAssertTrue(state.sessions.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repository.paths.codexHome(account.id).path))
        XCTAssertFalse(store.canRetireProfile(account.id))
    }

    @MainActor
    func testNoOpEditDoesNotWriteOrAppendActivity() throws {
        let account = Account(name: "Existing account")
        try repository.save(StoredState(accounts: [account]))
        let store = AccountStore(paths: repository.paths)
        let before = try Data(contentsOf: repository.paths.stateFile)
        XCTAssertTrue(store.save(account))
        XCTAssertEqual(try Data(contentsOf: repository.paths.stateFile), before)
        XCTAssertTrue(store.activities.isEmpty)
    }

    @MainActor
    func testEditingAndFavoritingDoNotOpenAWindow() throws {
        let app = try makeFixture()
        let account = Account(name: "Existing account")
        try repository.save(StoredState(accounts: [account], customAppPath: app.path))
        let store = AccountStore(paths: repository.paths)
        var edited = account
        edited.name = "Renamed account"
        edited.note = "Updated note"

        XCTAssertTrue(store.save(edited))
        store.toggleFavorite(edited)

        let state = try repository.load()
        XCTAssertEqual(state.accounts[0].name, edited.name)
        XCTAssertTrue(state.accounts[0].isFavorite)
        XCTAssertNil(state.accounts[0].lastOpenedAt)
        XCTAssertTrue(state.sessions.isEmpty)
        XCTAssertTrue(store.runningIDs.isEmpty)
        XCTAssertEqual(state.activities.map(\.message), [ActivityAction.updated.rawValue, ActivityAction.updated.rawValue])
        XCTAssertFalse(FileManager.default.fileExists(atPath: repository.paths.profile(account.id).path))
    }

    @MainActor
    func testLaunchFailureKeepsAccountAndExplainsHowToRetry() throws {
        try repository.save(StoredState(customAppPath: root.appendingPathComponent("Missing.app").path))
        let store = AccountStore(paths: repository.paths)
        store.showEditor = true
        let account = Account(name: "Retry sign-in")

        XCTAssertTrue(store.save(account))
        XCTAssertFalse(store.showEditor)
        XCTAssertEqual(store.errorMessage, L10n.format("error.account.login", account.name,
                                                     LaunchError.missingApp.localizedDescription))
        XCTAssertTrue(store.runningIDs.isEmpty)
        XCTAssertTrue(store.launchingIDs.isEmpty)
        let state = try repository.load()
        XCTAssertEqual(state.accounts, [account])
        XCTAssertTrue(state.sessions.isEmpty)
        XCTAssertEqual(state.activities.map(\.message), [ActivityAction.added.rawValue])
    }

    @MainActor
    func testFailedSaveDoesNotLaunchOrDismissEditor() throws {
        let app = try makeFixture()
        try repository.save(StoredState(customAppPath: app.path))
        let store = AccountStore(paths: repository.paths)
        store.showEditor = true
        try FileManager.default.removeItem(at: repository.paths.stateFile)
        try FileManager.default.createDirectory(at: repository.paths.stateFile, withIntermediateDirectories: false)
        let account = Account(name: "Unable to save")

        XCTAssertFalse(store.save(account))
        XCTAssertTrue(store.showEditor)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.activities.isEmpty)
        XCTAssertTrue(store.runningIDs.isEmpty)
        XCTAssertTrue(store.launchingIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repository.paths.profile(account.id).path))
    }

    @MainActor
    func testAnUnrelatedLivePIDCannotRecoverAWindowOrAllowRetirement() throws {
        let other = Account(name: "Removed account")
        let unrelated = try XCTUnwrap(ProcessIdentity.capture(pid: getpid()))
        let stale = WindowSession(accountID: other.id, process: unrelated)
        try repository.save(StoredState(sessions: [stale]))
        let store = AccountStore(paths: repository.paths)
        XCTAssertTrue(store.runningIDs.isEmpty)
        XCTAssertFalse(store.canRetireProfile(other.id))
    }

    @MainActor
    func testRemovingAnAccountRetainsHistoryAndCredentialFiles() throws {
        let account = Account(name: "Old profile")
        try repository.paths.prepare(account.id)
        try repository.save(StoredState(accounts: [account]))
        let store = AccountStore(paths: repository.paths)
        let home = repository.paths.codexHome(account.id)
        let files = ["auth.json", "sessions/example.jsonl"].map { home.appendingPathComponent($0) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"), withIntermediateDirectories: false)
        for file in files { try Data("test data".utf8).write(to: file) }
        store.remove(account)
        XCTAssertTrue(try repository.load().accounts.isEmpty)
        for file in files { XCTAssertEqual(try Data(contentsOf: file), Data("test data".utf8)) }
        XCTAssertFalse(store.open(account))
    }

    private func makeFixture() throws -> URL {
        let bundle = root.appendingPathComponent("Fixture.app")
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.openai.codex", "CFBundleExecutable": "Fixture",
            "CFBundleName": "Sign-in Fixture", "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let executable = macOS.appendingPathComponent("Fixture")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$CODEX_HOME" "$CODEX_ELECTRON_USER_DATA_PATH" "$1" > "$CODEX_HOME/launch-observed.txt"
        exec /bin/sleep 10
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return bundle
    }
}
