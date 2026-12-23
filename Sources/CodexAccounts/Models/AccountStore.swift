import AppKit
import SwiftUI

enum AccountFilter: String, CaseIterable {
    case all, running
    var title: String { L10n.string(rawValue) }
}
enum AppPage: Hashable { case accounts, activity }

@MainActor
final class AccountStore: ObservableObject {
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var activities: [Activity] = []
    @Published private(set) var runningIDs: Set<UUID> = []
    @Published private(set) var launchingIDs: Set<UUID> = []
    @Published private(set) var desktopApp: DesktopApp?
    @Published var page: AppPage = .accounts
    @Published var filter: AccountFilter = .all
    @Published var search = ""
    @Published var editorAccount: Account?
    @Published var showEditor = false
    @Published var showSettings = false
    @Published var accountToRemove: Account?
    @Published var errorMessage: String?
    @Published var toast: String?
    private(set) var storageReadOnly = false
    let isDemo: Bool
    let paths: ManagedPaths
    private let repository: AccountRepository
    private let launcher: AppLauncher
    @Published private(set) var refreshWarnings = Set<UUID>()
    private struct RefreshCheck {
        var baseline: Set<String>?
        var previous = Set<String>()
        var next = ContinuousClock.now + .seconds(25)
    }
    private var refreshChecks: [UUID: RefreshCheck] = [:]
    private var customAppPath: String?
    private var toastTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    init(isDemo: Bool = false, paths: ManagedPaths = .applicationSupport, launcher: AppLauncher? = nil) {
        self.launcher = launcher ?? AppLauncher()
        self.isDemo = isDemo
        self.paths = paths
        repository = AccountRepository(paths: paths)
        if isDemo {
            accounts = Account.examples
            runningIDs = [accounts[0].id]
            activities = [Activity(accountName: accounts[0].name, message: ActivityAction.opened.rawValue,
                                   date: Date().addingTimeInterval(-600))]
        } else {
            do {
                let state = try repository.load()
                accounts = state.accounts
                activities = state.activities
                customAppPath = state.customAppPath
                // Old state is useful for protecting files, but never activate a
                // window solely because a saved PID and launch time still match.
                self.launcher.restore(RunningProfiles.discover(paths: paths).sessions)
                runningIDs = Set(self.launcher.currentSessions.map(\.accountID))
            } catch {
                storageReadOnly = true
                errorMessage = L10n.format("error.storage.load", error.localizedDescription)
            }
        }
        refreshApp()
        if !isDemo {
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    self?.reconcileWindows()
                }
            }
        }
    }

    deinit {
        monitorTask?.cancel()
        toastTask?.cancel()
    }

    var visibleAccounts: [Account] {
        accounts.filter {
            (filter == .all || runningIDs.contains($0.id))
                && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
                    || $0.note.localizedCaseInsensitiveContains(search))
        }.sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            return $0.createdAt < $1.createdAt
        }
    }

    func addAccount() {
        editorAccount = nil
        showEditor = true
    }

    func edit(_ account: Account) {
        editorAccount = account
        showEditor = true
    }

    @discardableResult
    func save(_ account: Account) -> Bool {
        do {
            guard !storageReadOnly else { throw StorageError.unsupportedVersion }
            let validated = try account.validated()
            let oldAccounts = accounts
            let oldActivities = activities
            let existing = accounts.firstIndex(where: { $0.id == validated.id })
            if let existing {
                var edit = validated
                // A launch may have completed while the editor was open.
                edit.lastOpenedAt = accounts[existing].lastOpenedAt
                if edit == accounts[existing] { showEditor = false; return true }
                accounts[existing] = edit
            } else {
                accounts.append(validated)
            }
            record(validated.name, existing == nil ? .added : .updated, symbol: existing == nil ? "plus" : "pencil")
            do { try persist() } catch {
                accounts = oldAccounts
                activities = oldActivities
                throw error
            }
            showEditor = false
            if existing == nil {
                page = .accounts
                filter = .all
                search = ""
                // The account is already saved. A launch failure should leave it
                // available to retry instead of asking the user to add it again.
                if !open(validated, newAccount: true) {
                    errorMessage = L10n.format("error.account.login", validated.name,
                                               errorMessage ?? LaunchError.exitedEarly.localizedDescription)
                    notify(L10n.string("toast.added"))
                }
            } else {
                notify(L10n.string("toast.updated"))
            }
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }

    func toggleFavorite(_ account: Account) {
        var updated = account
        updated.isFavorite.toggle()
        _ = save(updated)
    }

    func remove(_ account: Account) {
        guard !launchingIDs.contains(account.id), accounts.contains(where: { $0.id == account.id }) else { return }
        let oldAccounts = accounts
        let oldActivities = activities
        accounts.removeAll { $0.id == account.id }
        record(account.name, .removed, symbol: "minus")
        do { try persist(); notify(L10n.string("toast.removed")) }
        catch { accounts = oldAccounts; activities = oldActivities; errorMessage = error.localizedDescription }
    }

    @discardableResult
    func open(_ account: Account, newAccount: Bool = false) -> Bool {
        let id = account.id
        guard !storageReadOnly, accounts.contains(where: { $0.id == id }) else { return false }
        if isDemo {
            runningIDs.insert(id)
            record(account.name, .demoOpened)
            notify(L10n.format("toast.demo.opened", account.name))
            return true
        }
        guard !launchingIDs.contains(id) else { return true }
        if !launcher.isRunning(id) {
            if runningIDs.contains(id) {
                // Reconcile the previous exit before a fast reopen replaces its PID.
                reconcileWindows()
            } else {
                // A client update may have relaunched a window with a new PID.
                launcher.restore(RunningProfiles.discover(paths: paths).sessions.filter { $0.accountID == id })
            }
        }
        if launcher.isRunning(id) {
            runningIDs.insert(id)
            launcher.activate(id)
            return true
        }
        refreshApp()
        guard let app = desktopApp else { errorMessage = LaunchError.missingApp.localizedDescription; return false }
        launchingIDs.insert(id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.launchingIDs.remove(id) }
            let before = ProfileStorage.refreshDirectories(paths: self.paths, id: id)
            do {
                try await self.launcher.launch(account: account, app: app, paths: self.paths)
                self.runningIDs.insert(id)
                if let index = self.accounts.firstIndex(where: { $0.id == id }) {
                    self.accounts[index].lastOpenedAt = Date()
                }
                let name = self.accounts.first { $0.id == id }?.name ?? account.name
                self.record(name, .opened)
                self.persistReportingError()
                self.notify(L10n.format("toast.opened", name))
                self.refreshChecks[id] = RefreshCheck(baseline: before)
            } catch {
                self.errorMessage = newAccount
                    ? L10n.format("error.account.login", account.name, error.localizedDescription)
                    : error.localizedDescription
            }
        }
        return true
    }

    // Use the existing process monitor. Only inspect names, never the helper bundles.
    private func checkRefresh(_ id: UUID, now: ContinuousClock.Instant) {
        guard var check = refreshChecks[id], now >= check.next else { return }
        check.next = now + .seconds(60)
        defer { refreshChecks[id] = check }
        // An unreadable directory is not evidence of cleanup.
        guard let names = ProfileStorage.refreshDirectories(paths: paths, id: id) else { return }
        let baseline = check.baseline ?? names
        check.baseline = baseline.intersection(names)
        let added = names.subtracting(baseline)
        let warning = !added.isDisjoint(with: check.previous)
        if warning != refreshWarnings.contains(id) {
            if warning { refreshWarnings.insert(id) }
            else { refreshWarnings.remove(id) }
        }
        // Confirm new candidates promptly and notice cleanup while a warning is visible.
        if !added.isEmpty { check.next = now + .seconds(10) }
        check.previous = added
    }

    func canRetireProfile(_ id: UUID) -> Bool {
        guard !isDemo, !storageReadOnly, !runningIDs.contains(id), !launchingIDs.contains(id),
              !accounts.contains(where: { $0.id == id }), !launcher.isRunning(id),
              FileManager.default.fileExists(atPath: paths.stateFile.path),
              let saved = try? repository.load(),
              !saved.accounts.contains(where: { $0.id == id }),
              !saved.sessions.contains(where: { $0.accountID == id && $0.process.isCurrent }) else { return false }
        let found = RunningProfiles.discover(paths: paths)
        return found.complete && !found.sessions.contains { $0.accountID == id }
    }

    func refreshApp() { desktopApp = DesktopApp.detect(customPath: customAppPath) }

    func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = L10n.string("app.choose.message")
        panel.prompt = L10n.string("app.choose.prompt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let selected = try DesktopApp(url: url)
            let oldPath = customAppPath
            customAppPath = url.path
            do { try persist() } catch { customAppPath = oldPath; throw error }
            desktopApp = selected
        } catch { errorMessage = error.localizedDescription }
    }

    func resetAppSelection() {
        let oldPath = customAppPath
        customAppPath = nil
        do { try persist(); refreshApp() }
        catch { customAppPath = oldPath; errorMessage = error.localizedDescription }
    }

    func revealData(for account: Account? = nil) {
        if isDemo { notify(L10n.string("toast.demo.data")); return }
        let url = account.map { paths.profile($0.id) } ?? paths.root
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else { notify(L10n.string("toast.data.unavailable")) }
    }

    private func record(_ name: String, _ action: ActivityAction, symbol: String = "arrow.up.right") {
        activities.insert(Activity(accountName: name, message: action.rawValue, symbol: symbol), at: 0)
        activities = Array(activities.prefix(100))
    }

    private func persist() throws {
        guard !isDemo else { return }
        guard !storageReadOnly else { throw StorageError.unsupportedVersion }
        try repository.save(StoredState(accounts: accounts, activities: activities, customAppPath: customAppPath,
                                        sessions: launcher.currentSessions))
    }

    // One exit path for both newly launched and restored processes. Launch
    // Services doesn't expose a child exit code. Never record an exit twice.
    func reconcileWindows(now: ContinuousClock.Instant = .now) {
        var current = Set(launcher.currentSessions.map(\.accountID))
        if !runningIDs.isSubset(of: current) {
            launcher.restore(RunningProfiles.discover(paths: paths).sessions)
            current = Set(launcher.currentSessions.map(\.accountID))
        }
        for id in current { checkRefresh(id, now: now) }
        guard current != runningIDs else { return }
        for id in runningIDs.subtracting(current) {
            refreshChecks.removeValue(forKey: id)
            refreshWarnings.remove(id)
            if let account = accounts.first(where: { $0.id == id }) {
                record(account.name, .closed, symbol: "xmark")
            }
        }
        runningIDs = current
        persistReportingError()
    }

    private func persistReportingError() {
        do { try persist() } catch { errorMessage = L10n.format("error.storage.save", error.localizedDescription) }
    }

    private func notify(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
