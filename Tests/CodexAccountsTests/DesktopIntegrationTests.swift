import AppKit
import XCTest
@testable import CodexAccounts

/// Opt in with CODEX_ACCOUNTS_DESKTOP_TEST=1. Requires the installed client
/// and a GUI session. No sign-in, user profile or existing window is used.
@MainActor
final class DesktopIntegrationTests: XCTestCase {
    func testCheckForOtherProcessesUsingAnUnlistedFolder() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CODEX_ACCOUNTS_DESKTOP_TEST"] == "1")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Codex Storage Test " + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let idle = await ProfileStorage.noOtherUsers(root)
        XCTAssertTrue(idle)
        // A populated but idle folder makes macOS lsof 4.91 return 1.
        let desktop = root.appendingPathComponent("user-data")
        try fm.createDirectory(at: desktop, withIntermediateDirectories: false)
        try Data([42]).write(to: root.appendingPathComponent("sample"))
        let populated = await ProfileStorage.noOtherUsers(root)
        XCTAssertTrue(populated)
        let handle = try FileHandle(forReadingFrom: root.appendingPathComponent("sample"))
        let openHere = await ProfileStorage.noOtherUsers(root)
        try handle.close()
        XCTAssertFalse(openHere)
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["15"]
        other.currentDirectoryURL = desktop
        try other.run()
        defer { if other.isRunning { other.terminate() }; other.waitUntilExit() }
        let busy = await ProfileStorage.noOtherUsers(root)
        XCTAssertFalse(busy)
    }

    func testTwoIndependentDesktopInstancesAndHelperRefresh() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CODEX_ACCOUNTS_DESKTOP_TEST"] == "1")
        let app = try DesktopApp(url: URL(fileURLWithPath: "/Applications/ChatGPT.app"))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Codex Accounts Test " + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let paths = ManagedPaths(root: root)
        let existing = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
            .map(\.processIdentifier))
        let profiles = [Account(name: "A"), Account(name: "B")]
        let launcher = AppLauncher()
        let source = app.url.appendingPathComponent("Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app")
        let seed = ProcessInfo.processInfo.environment["CODEX_ACCOUNTS_HELPER_FIXTURE"]
            .map { URL(fileURLWithPath: $0) } ?? source
        func version(_ url: URL) throws -> String {
            let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "com.openai.sky.CUAService")
            return try XCTUnwrap(plist["CFBundleShortVersionString"] as? String)
        }
        func receipt(_ id: UUID) -> URL {
            paths.userData(id).appendingPathComponent("computer-use-helper.receipt")
        }
        func installed(_ id: UUID) -> URL {
            paths.codexHome(id).appendingPathComponent("computer-use/Codex Computer Use.app")
        }
        func closeTestWindows() async {
            var closing = Set(launcher.currentSessions.map(\.process.pid))
            for session in RunningProfiles.discover(paths: paths).sessions {
                guard profiles.contains(where: { $0.id == session.accountID }),
                      !existing.contains(session.process.pid), session.process.isCurrent,
                      let app = NSRunningApplication(processIdentifier: session.process.pid) else { continue }
                closing.insert(session.process.pid)
                _ = app.terminate()
            }
            for _ in 0..<100 {
                // AppKit's application list can lag behind process termination.
                // Wait for the same list used by the final cleanup assertion.
                let registered = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
                if closing.isDisjoint(with: registered.map(\.processIdentifier)),
                   launcher.currentSessions.isEmpty,
                   RunningProfiles.discover(paths: paths).sessions.isEmpty { return }
                try? await Task.sleep(for: .milliseconds(150))
            }
            XCTFail("Timed out waiting for test clients to exit and unregister")
        }

        do {
            for (index, account) in profiles.enumerated() {
                try paths.prepare(account.id)
                let canary = paths.codexHome(account.id).appendingPathComponent("test-marker")
                try Data(account.name.utf8).write(to: canary)
                if index == 1 {
                    // Exercise replacement of an existing app, without an update receipt.
                    try fm.createDirectory(at: installed(account.id).deletingLastPathComponent(),
                                           withIntermediateDirectories: true)
                    try fm.copyItem(at: seed, to: installed(account.id))
                    print("Helper upgrade test", try version(seed), "->", try version(source))
                }
                try await launcher.launch(account: account, app: app, paths: paths)
            }
            let opened = launcher.currentSessions
            let pids = Set(opened.map(\.process.pid))
            XCTAssertEqual(pids.count, 2)
            XCTAssertTrue(pids.isDisjoint(with: existing))
            print("Managed test PIDs", pids.sorted())
            for _ in 0..<100 {
                if profiles.allSatisfy({ fm.fileExists(atPath: receipt($0.id).path) }) { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            try await Task.sleep(for: .seconds(12))
            XCTAssertEqual(launcher.currentSessions, opened)
            let found = RunningProfiles.discover(paths: paths)
            XCTAssertEqual(Set(found.sessions.map(\.accountID)), Set(profiles.map(\.id)))
            let restored = AppLauncher()
            restored.restore(found.sessions)
            for account in profiles {
                let id = account.id
                XCTAssertTrue(restored.isRunning(id))
                try await restored.launch(account: account, app: app, paths: paths)
                XCTAssertEqual(ProfileStorage.refreshCount(paths: paths, id: id), 0)
                XCTAssertTrue(fm.fileExists(atPath: receipt(id).path))
                XCTAssertEqual(try version(installed(id)), try version(source))
                let unused = await ProfileStorage.noOtherUsers(paths.profile(id))
                XCTAssertFalse(unused)
                XCTAssertTrue(fm.fileExists(atPath: installed(id).appendingPathComponent("Contents/MacOS/SkyComputerUseService").path))
                XCTAssertEqual(try Data(contentsOf: paths.codexHome(id).appendingPathComponent("test-marker")), Data(account.name.utf8))
                let desktop = paths.userData(id).appendingPathComponent("Local State")
                XCTAssertTrue(fm.fileExists(atPath: desktop.path))
            }
            XCTAssertEqual(restored.currentSessions, opened)
            XCTAssertEqual(Set(RunningProfiles.discover(paths: paths).sessions.map(\.process.pid)), pids)
            await closeTestWindows()
            XCTAssertTrue(launcher.currentSessions.isEmpty)
            XCTAssertTrue(RunningProfiles.discover(paths: paths).sessions.isEmpty)
            // Both client instances exited. Repeat a genuine cold launch and
            // verify that the helper was reused, not replaced under the same version.
            let before = try profiles.map { try fm.attributesOfItem(atPath: installed($0.id).path)[.systemFileNumber] as? NSNumber }
            let receipts = try profiles.map { try Data(contentsOf: receipt($0.id)) }
            for account in profiles {
                try await launcher.launch(account: account, app: app, paths: paths)
            }
            let secondPIDs = Set(launcher.currentSessions.map(\.process.pid))
            print("Managed test PIDs (second launch)", secondPIDs.sorted())
            XCTAssertEqual(secondPIDs.count, 2)
            XCTAssertTrue(secondPIDs.isDisjoint(with: existing.union(pids)))
            try await Task.sleep(for: .seconds(15))
            XCTAssertEqual(Set(launcher.currentSessions.map(\.process.pid)), secondPIDs)
            for (index, account) in profiles.enumerated() {
                let id = account.id
                let inode = try fm.attributesOfItem(atPath: installed(id).path)[.systemFileNumber] as? NSNumber
                XCTAssertNotNil(inode)
                XCTAssertEqual(inode, before[index])
                XCTAssertEqual(try Data(contentsOf: receipt(id)), receipts[index])
                XCTAssertEqual(ProfileStorage.refreshCount(paths: paths, id: id), 0)
                XCTAssertEqual(try Data(contentsOf: paths.codexHome(id).appendingPathComponent("test-marker")), Data(account.name.utf8))
            }
            await closeTestWindows()
            XCTAssertTrue(launcher.currentSessions.isEmpty)
            let stillRunning = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
                .map(\.processIdentifier))
            XCTAssertTrue(existing.isSubset(of: stillRunning))
            guard pids.count == 2, secondPIDs.count == 2, pids.union(secondPIDs).isDisjoint(with: stillRunning) else {
                XCTFail("Test clients still running")
                return
            }
            try fm.removeItem(at: root)
        } catch {
            await closeTestWindows()
            throw error
        }
    }
}
