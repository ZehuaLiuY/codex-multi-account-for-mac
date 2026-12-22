import AppKit
import XCTest
@testable import CodexAccounts

/// Tests only. Executes a temporary script to observe the arguments of a
/// workspace launch without registering a mock com.openai.codex with macOS.
@MainActor
final class FixtureRunner {
    var children = [Process]()

    func open(_ url: URL, _ configuration: NSWorkspace.OpenConfiguration) async throws -> ProcessIdentity {
        XCTAssertTrue(configuration.createsNewApplicationInstance)
        XCTAssertFalse(configuration.allowsRunningApplicationSubstitution)
        XCTAssertTrue(configuration.activates)
        XCTAssertEqual(Set(configuration.environment.keys), ["CODEX_HOME", "CODEX_ELECTRON_USER_DATA_PATH"])
        let process = Process()
        process.executableURL = url.appendingPathComponent("Contents/MacOS/Fixture")
        process.environment = configuration.environment
        process.arguments = configuration.arguments
        try process.run()
        children.append(process)
        return try XCTUnwrap(ProcessIdentity.capture(pid: process.processIdentifier))
    }

    func stop() {
        for child in children where child.isRunning { child.terminate() }
        for child in children { child.waitUntilExit() }
    }
}

final class LauncherTests: XCTestCase {
    @MainActor
    func testTwoProfilesLaunchConcurrentlyWithIndependentEnvironments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CodexAccountsLauncherTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundleURL = root.appendingPathComponent("Fixture.app")
        let macOS = bundleURL.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.openai.codex", "CFBundleExecutable": "Fixture",
            "CFBundleName": "Test Fixture", "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        let executable = macOS.appendingPathComponent("Fixture")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$CODEX_HOME" "$CODEX_ELECTRON_USER_DATA_PATH" "$1" "${CODEX_ACCESS_TOKEN-unset}" "${OPENAI_API_KEY-unset}" > "$CODEX_HOME/launch-observed.txt"
        /bin/sleep 1
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let app = try DesktopApp(url: bundleURL)
        let paths = ManagedPaths(root: root.appendingPathComponent("managed"))
        let fixture = FixtureRunner()
        defer { fixture.stop() }
        let launcher = AppLauncher(opener: fixture.open)
        let first = Account(name: "个人"), second = Account(name: "工作")
        async let one: Void = launcher.launch(account: first, app: app, paths: paths)
        async let two: Void = launcher.launch(account: second, app: app, paths: paths)
        _ = try await (one, two)
        XCTAssertTrue(launcher.isRunning(first.id))
        XCTAssertTrue(launcher.isRunning(second.id))
        XCTAssertEqual(launcher.currentSessions.count, 2)
        XCTAssertNotEqual(launcher.currentSessions[0].process.pid, launcher.currentSessions[1].process.pid)
        let restored = AppLauncher()
        restored.restore(launcher.currentSessions)
        XCTAssertTrue(restored.isRunning(first.id))
        XCTAssertTrue(restored.isRunning(second.id))
        try await launcher.launch(account: first, app: app, paths: paths)
        XCTAssertEqual(launcher.currentSessions.count, 2)
        XCTAssertEqual(fixture.children.count, 2)
        for _ in 0..<100 where fixture.children.contains(where: { $0.isRunning }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(fixture.children.contains(where: { $0.isRunning }))
        for account in [first, second] {
            let observed = try String(contentsOf: paths.codexHome(account.id).appendingPathComponent("launch-observed.txt"))
                .split(separator: "\n").map(String.init)
            XCTAssertEqual(observed, [paths.codexHome(account.id).path, paths.userData(account.id).path,
                                       "--user-data-dir=" + paths.userData(account.id).path, "unset", "unset"])
        }
        XCTAssertTrue(launcher.currentSessions.isEmpty)
        XCTAssertTrue(restored.currentSessions.isEmpty)
    }

    func testUnrelatedDesktopApplicationIsRejected() {
        XCTAssertThrowsError(try DesktopApp(url: URL(fileURLWithPath: "/System/Applications/TextEdit.app")))
    }
}
