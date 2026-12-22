import AppKit
import Foundation
import Security

struct DesktopApp: Equatable {
    let url: URL
    let executable: URL
    let name: String
    let version: String

    init(url: URL) throws {
        guard url.pathExtension == "app", let bundle = Bundle(url: url),
              bundle.bundleIdentifier == "com.openai.codex",
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw LaunchError.invalidApp
        }
        self.url = url
        self.executable = executable
        self.name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        self.version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    static func detect(customPath: String?) -> DesktopApp? {
        if let customPath { return try? DesktopApp(url: URL(fileURLWithPath: customPath)) }
        for path in ["/Applications/ChatGPT.app", "/Applications/Codex.app",
                     NSHomeDirectory() + "/Applications/ChatGPT.app", NSHomeDirectory() + "/Applications/Codex.app"] {
            if let app = try? DesktopApp(url: URL(fileURLWithPath: path)) { return app }
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            return try? DesktopApp(url: url)
        }
        return nil
    }
}

// Match the official macOS desktop client's Developer ID, without pinning
// a single release or certificate. Bundle identifiers alone are not proof of origin.
enum ClientSignature {
    private static let requirement: SecRequirement? = {
        var requirement: SecRequirement?
        let rule = """
        identifier "com.openai.codex" and anchor apple generic
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        and certificate leaf[subject.OU] = "2DC432GLL2"
        """
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }()

    static func accepts(bundle: URL) async -> Bool {
        var code: SecStaticCode?
        guard let requirement,
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    static func accepts(pid: pid_t) -> Bool {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

struct LaunchPlan {
    let arguments: [String]
    let environment: [String: String]

    init(accountID: UUID, paths: ManagedPaths) {
        let userData = paths.userData(accountID).path
        arguments = ["--user-data-dir=" + userData]
        // Launch Services supplies the normal login environment. Never forward the
        // manager's credentials, IPC endpoints or other account-specific variables.
        environment = [
            "CODEX_HOME": paths.codexHome(accountID).path,
            "CODEX_ELECTRON_USER_DATA_PATH": userData
        ]
    }

    @MainActor
    var configuration: NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.activates = true
        config.arguments = arguments
        config.environment = environment
        return config
    }
}

@MainActor
final class AppLauncher {
    typealias Opener = @MainActor (URL, NSWorkspace.OpenConfiguration) async throws -> ProcessIdentity
    private let opener: Opener?
    private var sessions: [UUID: WindowSession] = [:]
    private var opening = Set<UUID>()

    init(opener: Opener? = nil) {
        self.opener = opener
    }

    // Let Launch Services start a standalone GUI application. Spawning the inner
    // executable directly makes the manager responsible for the client's helpers.
    static func openApplication(_ url: URL, _ configuration: NSWorkspace.OpenConfiguration) async throws -> ProcessIdentity {
        let target = url.resolvingSymlinksInPath()
        guard await ClientSignature.accepts(bundle: target) else { throw LaunchError.untrusted }
        let app = try await NSWorkspace.shared.openApplication(at: target, configuration: configuration)
        guard !app.isTerminated, app.bundleIdentifier == "com.openai.codex",
              ClientSignature.accepts(pid: app.processIdentifier),
              let identity = ProcessIdentity.capture(pid: app.processIdentifier) else {
            throw LaunchError.exitedEarly
        }
        return identity
    }

    var currentSessions: [WindowSession] {
        sessions.values.filter { $0.process.isCurrent }.sorted { $0.accountID.uuidString < $1.accountID.uuidString }
    }

    func restore(_ saved: [WindowSession]) {
        for session in saved where session.process.isCurrent && !opening.contains(session.accountID) {
            sessions[session.accountID] = session
        }
    }

    func isRunning(_ id: UUID) -> Bool { sessions[id]?.process.isCurrent == true }

    func activate(_ id: UUID) {
        guard let session = sessions[id], session.process.isCurrent,
              let app = NSRunningApplication(processIdentifier: session.process.pid),
              app.bundleIdentifier == "com.openai.codex",
              ClientSignature.accepts(pid: app.processIdentifier) else { return }
        app.activate(options: [.activateAllWindows])
    }

    func launch(account: Account, app: DesktopApp, paths: ManagedPaths) async throws {
        let id = account.id
        if isRunning(id) { activate(id); return }
        guard opening.insert(id).inserted else { return }
        defer { opening.remove(id) }
        try paths.prepare(id)
        let plan = LaunchPlan(accountID: id, paths: paths)
        let identity: ProcessIdentity
        if let opener {
            identity = try await opener(app.url, plan.configuration)
        } else {
            identity = try await Self.openApplication(app.url, plan.configuration)
            guard RunningProfiles.inspect(pid: identity.pid, paths: paths) == .profile(id) else {
                // Do not associate an unrelated/default window with this profile.
                throw LaunchError.wrongProfile
            }
        }
        guard identity.isCurrent, !sessions.values.contains(where: {
            $0.accountID != id && $0.process == identity
        }) else { throw LaunchError.exitedEarly }
        sessions[id] = WindowSession(accountID: id, process: identity)
    }
}

enum LaunchError: LocalizedError {
    case invalidApp, missingApp, exitedEarly, wrongProfile, untrusted
    var errorDescription: String? {
        switch self {
        case .untrusted: L10n.string("error.app.signature")
        case .wrongProfile: L10n.string("error.app.profile")
        case .invalidApp: L10n.string("error.app.invalid")
        case .missingApp: L10n.string("error.app.missing")
        case .exitedEarly: L10n.string("error.app.start")
        }
    }
}
