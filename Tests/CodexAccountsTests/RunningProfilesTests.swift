import Foundation
import XCTest
@testable import CodexAccounts

final class RunningProfilesTests: XCTestCase {
    private let paths = ManagedPaths(root: URL(fileURLWithPath: "/Test Root/账号"))

    // Synthetic sysctl response. No running apps or actual account files are needed.
    private func arguments(_ args: [String], trailing: [String] = []) -> Data {
        var argc = Int32(args.count + 1)
        var bytes = withUnsafeBytes(of: &argc) { Data($0) }
        bytes.append(contentsOf: "/Applications/Test.app/Contents/MacOS/Test\0\0\0".utf8)
        for text in ["Test"] + args + trailing {
            bytes.append(contentsOf: text.utf8)
            bytes.append(0)
        }
        return bytes
    }

    func testMatchesOnlyTheProfileSelectedByLaunchPlan() {
        for id in [UUID(), UUID()] {
            let launch = LaunchPlan(accountID: id, paths: paths)
            let data = arguments(["--other", ""] + launch.arguments + ["--last"])
            XCTAssertEqual(RunningProfiles.parse(data, paths: paths), .profile(id))
        }
    }

    func testDefaultAppAndTrailingEnvironmentDoNotMatch() {
        let flag = "--user-data-dir=" + paths.userData(UUID()).path
        XCTAssertEqual(RunningProfiles.parse(arguments([], trailing: [flag]), paths: paths), .unmanaged)
        XCTAssertEqual(RunningProfiles.parse(arguments(["--note=" + flag]), paths: paths), .unmanaged)
    }

    func testMalformedOrAmbiguousArgumentsAreNotSafeForCleanup() {
        let path = paths.userData(UUID()).path
        let flag = "--user-data-dir=" + path
        for args in [[flag, flag], [flag, "--user-data-dir=/tmp"], ["--user-data-dir", path],
                     ["--", flag], ["--user-data-dir="], [flag + "/.."], [flag + "-other"],
                     ["--user-data-dir=/unrelated" + path]] {
            XCTAssertEqual(RunningProfiles.parse(arguments(args), paths: paths), .unknown)
        }
        let truncated = arguments([flag, "--last"]).dropLast()
        for data in [Data(), Data(repeating: 0, count: 16), truncated] {
            XCTAssertEqual(RunningProfiles.parse(data, paths: paths), .unknown)
        }
    }

    func testDirectoryChecksRejectProfileRedirects() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sandbox = ManagedPaths(root: root)
        let first = UUID(), second = UUID()
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        for id in [first, second] {
            try fm.createDirectory(at: sandbox.codexHome(id), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: sandbox.userData(first), withIntermediateDirectories: false)
        XCTAssertTrue(RunningProfiles.hasRealDirectories(first, paths: sandbox))
        XCTAssertFalse(RunningProfiles.hasRealDirectories(second, paths: sandbox))
        try fm.createSymbolicLink(at: sandbox.userData(second), withDestinationURL: sandbox.userData(first))
        XCTAssertFalse(RunningProfiles.hasRealDirectories(second, paths: sandbox))
        let third = UUID()
        try fm.createSymbolicLink(at: sandbox.profile(third), withDestinationURL: sandbox.profile(first))
        XCTAssertFalse(RunningProfiles.hasRealDirectories(third, paths: sandbox))
    }
}
