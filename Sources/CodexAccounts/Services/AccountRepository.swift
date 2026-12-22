import Darwin
import Foundation

struct ManagedPaths {
    let root: URL

    static var applicationSupport: ManagedPaths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ManagedPaths(root: support.appendingPathComponent("Codex Accounts", isDirectory: true))
    }

    var stateFile: URL { root.appendingPathComponent("accounts.json") }
    func profile(_ id: UUID) -> URL {
        root.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }
    func codexHome(_ id: UUID) -> URL { profile(id).appendingPathComponent("codex", isDirectory: true) }
    func userData(_ id: UUID) -> URL { profile(id).appendingPathComponent("user-data", isDirectory: true) }

    func prepare(_ id: UUID) throws {
        let profiles = try PrivateDirectory(root: root).child("profiles")
        let account = try profiles.child(profile(id).lastPathComponent)
        let home = try account.child(codexHome(id).lastPathComponent)
        _ = try account.child(userData(id).lastPathComponent)
        // Never read, chmod or replace an existing user configuration.
        if try !home.hasRegularFile("config.toml") {
            let initial = Data("cli_auth_credentials_store = \"file\"\n".utf8)
            try home.write(initial, to: "config.toml", replacing: false)
        }
    }
}

// Open each managed component relative to its parent descriptor. Checking the URL
// alone would allow a symlink swap between validation and a later chmod or write.
private final class PrivateDirectory {
    private let fd: Int32

    convenience init(root: URL, create: Bool = true) throws {
        let parent = root.deletingLastPathComponent()
        if create && !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        // O_NOFOLLOW requires a final component without a trailing slash.
        let path = (parent.path as NSString).appendingPathComponent(root.lastPathComponent)
        try self.init(parent: AT_FDCWD, name: path, create: create)
    }

    private init(parent: Int32, name: String, create: Bool) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = openat(parent, name, flags)
        if descriptor == -1 && errno == ENOENT && create {
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw posixFailure() }
            descriptor = openat(parent, name, flags)
        }
        guard descriptor >= 0 else {
            if errno == ELOOP || errno == ENOTDIR { throw StorageError.unsafeDirectory }
            throw posixFailure()
        }
        fd = descriptor
        if create { try ensureMode(fd, 0o700) }
    }

    deinit { close(fd) }

    func child(_ name: String) throws -> PrivateDirectory {
        try PrivateDirectory(parent: fd, name: name, create: true)
    }

    func hasRegularFile(_ name: String) throws -> Bool {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw posixFailure()
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1 else {
            throw StorageError.unsafeDirectory
        }
        return true
    }

    func read(_ name: String, repairingMode: Bool = false) throws -> Data? {
        guard try hasRegularFile(name) else { return nil }
        let descriptor = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixFailure() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixFailure() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1 else {
            throw StorageError.unsafeDirectory
        }
        if repairingMode { try ensureMode(descriptor, 0o600) }
        return try file.readToEnd() ?? Data()
    }

    func write(_ data: Data, to name: String, replacing: Bool) throws {
        let temporary = ".\(name).\(UUID().uuidString)"
        let descriptor = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixFailure() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try ensureMode(descriptor, 0o600)
            try file.write(contentsOf: data)
            try file.close()
            // Publish only complete files. Never overwrite a config created in parallel.
            let flags: UInt32 = replacing ? 0 : UInt32(RENAME_EXCL)
            guard renameatx_np(fd, temporary, fd, name, flags) == 0 else { throw posixFailure() }
        } catch {
            unlinkat(fd, temporary, 0)
            throw error
        }
    }
}

private func ensureMode(_ descriptor: Int32, _ mode: mode_t) throws {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw posixFailure() }
    if info.st_mode & 0o7777 != mode && fchmod(descriptor, mode) != 0 { throw posixFailure() }
}

private func posixFailure() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

struct AccountRepository {
    let paths: ManagedPaths

    func load() throws -> StoredState {
        let root: PrivateDirectory
        do {
            root = try PrivateDirectory(root: paths.root, create: false)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return StoredState()
        }
        guard let data = try root.read(paths.stateFile.lastPathComponent) else { return StoredState() }
        let state = try JSONDecoder().decode(StoredState.self, from: data)
        guard state.version == 1 else { throw StorageError.unsupportedVersion }
        guard Set(state.accounts.map(\.id)).count == state.accounts.count else { throw StorageError.duplicateIdentity }
        for account in state.accounts { _ = try account.validated() }
        return state
    }

    func save(_ state: StoredState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        let root = try PrivateDirectory(root: paths.root)
        let name = paths.stateFile.lastPathComponent
        let previous = try root.read(name, repairingMode: true)
        guard previous != data else { return }
        try root.write(data, to: name, replacing: previous != nil)
    }
}

enum StorageError: LocalizedError {
    case unsafeDirectory, unsupportedVersion, duplicateIdentity
    var errorDescription: String? {
        switch self {
        case .unsafeDirectory: L10n.string("error.storage.directory")
        case .unsupportedVersion: L10n.string("error.storage.version")
        case .duplicateIdentity: L10n.string("error.storage.duplicate")
        }
    }
}
