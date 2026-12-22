import XCTest
@testable import CodexAccounts

final class RepositoryTests: XCTestCase {
    private var root: URL!
    private var repository: AccountRepository!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CodexAccountsRepositoryTests-" + UUID().uuidString)
        repository = AccountRepository(paths: ManagedPaths(root: root))
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testRoundTripPreservesUnicodeProfileMetadata() throws {
        let account = Account(name: "工作 & personal", note: "我的独立空间", symbol: "briefcase", tint: .blue, isFavorite: true)
        try repository.save(StoredState(accounts: [account]))
        XCTAssertEqual(try repository.load().accounts, [account])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: repository.paths.stateFile.path)[.posixPermissions] as? Int, 0o600)
    }

    func testMissingStateStartsEmpty() throws {
        XCTAssertTrue(try repository.load().accounts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testUnchangedStateKeepsOriginalFileAndRepairsLoosePermissions() throws {
        let fm = FileManager.default
        let state = StoredState(accounts: [Account(name: "personal")])
        let file = repository.paths.stateFile
        try repository.save(state)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123456789)],
                             ofItemAtPath: file.path)
        let before = try fm.attributesOfItem(atPath: file.path)
        try repository.save(state)
        let unchanged = try fm.attributesOfItem(atPath: file.path)
        XCTAssertEqual(unchanged[.systemFileNumber] as? NSNumber, before[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(unchanged[.modificationDate] as? Date, before[.modificationDate] as? Date)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try repository.save(state)
        let repaired = try fm.attributesOfItem(atPath: file.path)
        XCTAssertEqual(repaired[.systemFileNumber] as? NSNumber, before[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(repaired[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try fm.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o700)
        try repository.save(StoredState())
        XCTAssertTrue(try repository.load().accounts.isEmpty)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["accounts.json"])
    }

    func testStateFileLinksNeverRedirectReadsOrWrites() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("target")
        let file = repository.paths.stateFile
        try fm.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try repository.load())
        XCTAssertThrowsError(try repository.save(StoredState()))
        XCTAssertFalse(fm.fileExists(atPath: target.path))
        let original = Data("{\"version\":1,\"accounts\":[]}".utf8)
        try original.write(to: target)
        XCTAssertThrowsError(try repository.load())
        XCTAssertThrowsError(try repository.save(StoredState()))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: file.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testHardLinkedStateCannotChangePermissionsOfOtherFile() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("other")
        try Data("preserve".utf8).write(to: target)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try fm.linkItem(at: target, to: repository.paths.stateFile)
        XCTAssertThrowsError(try repository.load())
        XCTAssertThrowsError(try repository.save(StoredState()))
        XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o644)
        XCTAssertEqual(try Data(contentsOf: target), Data("preserve".utf8))
    }

    func testSymlinkedManagedRootRefusesReadSaveAndPreparation() throws {
        let fm = FileManager.default
        let target = root.appendingPathComponent("target", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        let redirected = AccountRepository(paths: ManagedPaths(root: alias))
        XCTAssertThrowsError(try redirected.load())
        XCTAssertThrowsError(try redirected.save(StoredState()))
        XCTAssertThrowsError(try redirected.paths.prepare(UUID()))
        XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o755)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testOlderStateWithoutWindowSessionsLoads() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{\"version\":1,\"accounts\":[]}".utf8).write(to: repository.paths.stateFile)
        XCTAssertTrue(try repository.load().sessions.isEmpty)
    }

    func testReusedProcessIDDoesNotMatchSavedWindow() throws {
        let identity = try XCTUnwrap(ProcessIdentity.capture(pid: getpid()))
        XCTAssertTrue(identity.isCurrent)
        let stale = ProcessIdentity(pid: identity.pid, startSeconds: identity.startSeconds + 1,
                                    startMicroseconds: identity.startMicroseconds)
        XCTAssertFalse(stale.isCurrent)
        XCTAssertNil(ProcessIdentity.capture(pid: -1))
    }

    @MainActor
    func testWindowRestorationIgnoresStaleProcesses() throws {
        let launcher = AppLauncher()
        let id = UUID()
        let identity = try XCTUnwrap(ProcessIdentity.capture(pid: getpid()))
        launcher.restore([WindowSession(accountID: id, process: identity)])
        XCTAssertTrue(launcher.isRunning(id))
        let staleID = UUID()
        launcher.restore([WindowSession(accountID: staleID,
                                        process: ProcessIdentity(pid: identity.pid, startSeconds: 0, startMicroseconds: 0))])
        XCTAssertFalse(launcher.isRunning(staleID))
        XCTAssertEqual(launcher.currentSessions.count, 1)
    }

    func testCorruptStateIsNeverSilentlyOverwritten() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = Data("not-valid-json".utf8)
        try original.write(to: repository.paths.stateFile)
        XCTAssertThrowsError(try repository.load())
        XCTAssertEqual(try Data(contentsOf: repository.paths.stateFile), original)
    }

    func testUnsupportedVersionAndDuplicateIdentitiesAreRejected() throws {
        var state = StoredState()
        state.version = 99
        try repository.save(state)
        XCTAssertThrowsError(try repository.load())
        let account = Account(name: "个人")
        try repository.save(StoredState(accounts: [account, account]))
        XCTAssertThrowsError(try repository.load())
    }

    func testAccountValidationTrimsWhitespaceAndRejectsInvalidInput() throws {
        XCTAssertEqual(try Account(name: "  工作 \n", note: "  备注 ").validated().name, "工作")
        XCTAssertEqual(try Account(name: "工作", note: "  备注 ").validated().note, "备注")
        XCTAssertThrowsError(try Account(name: " \n ").validated())
        XCTAssertThrowsError(try Account(name: String(repeating: "名", count: 41)).validated())
        XCTAssertThrowsError(try Account(name: "工作", symbol: "missing-symbol").validated())
    }

    @MainActor
    func testDemoChangesNeverCreatePersistentAccountData() {
        let store = AccountStore(isDemo: true, paths: repository.paths)
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertTrue(store.save(Account(name: "演示添加")))
        XCTAssertTrue(store.runningIDs.contains(store.accounts.last!.id))
        store.remove(store.accounts.last!)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testStoreRefusesToOverwriteUnreadableState() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = Data("broken-data".utf8)
        try original.write(to: repository.paths.stateFile)
        let store = AccountStore(paths: repository.paths)
        XCTAssertTrue(store.storageReadOnly)
        XCTAssertFalse(store.save(Account(name: "不应该保存")))
        XCTAssertEqual(try Data(contentsOf: repository.paths.stateFile), original)
    }
}
