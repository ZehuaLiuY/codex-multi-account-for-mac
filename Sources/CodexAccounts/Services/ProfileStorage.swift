import Darwin
import Foundation

enum ProfileStorage {
    enum Category: String, CaseIterable {
        case sessions, media, databases, logs, plugins, desktop, helper, updates, other

        // Only the first few components matter. Never open a transcript, database or credential.
        static func classify(_ path: ArraySlice<String>) -> Self {
            if path.first == "user-data" { return .desktop }
            guard path.first == "codex", let name = path.dropFirst().first else { return .other }
            switch name {
            case "sessions", "archived_sessions": return .sessions
            case "generated_images", "visualizations", "artifacts": return .media
            case "computer-use":
                if path.count > 3, path.dropFirst(2).first?.hasPrefix(".refresh-") == true { return .updates }
                return .helper
            case "log", "logs": return .logs
            case "plugins", "cache", ".tmp", "tmp": return .plugins
            case "sqlite": return .databases
            default:
                guard path.count == 2, [".sqlite", ".sqlite-shm", ".sqlite-wal", ".sqlite-journal"]
                    .contains(where: { name.hasSuffix($0) }) else { return .other }
                return name.hasPrefix("logs_") || name.hasPrefix("logs.") ? .logs : .databases
            }
        }
    }

    struct Usage: Identifiable, Equatable {
        let id: UUID
        let bytes: Int64?
        let refreshes: Int?
        let breakdown: [Category: Int64]
        var refreshBytes: Int64 { breakdown[.updates, default: 0] }
        fileprivate let rootInode: ino_t?
        fileprivate let fingerprint: Int?
        var complete: Bool { fingerprint != nil }
    }

    // Do not follow a link at any managed directory boundary, including a dangling link.
    private static func info(_ url: URL) throws -> stat? {
        var value = stat()
        let path = url.path
        if lstat(path.hasSuffix("/") ? String(path.dropLast()) : path, &value) == 0 { return value }
        if errno == ENOENT { return nil }
        throw StorageError.unsafeDirectory
    }

    private static func directory(_ url: URL) throws -> stat? {
        guard let value = try info(url) else { return nil }
        guard value.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw StorageError.unsafeDirectory }
        return value
    }

    private static func profiles(_ paths: ManagedPaths) throws -> URL? {
        let parent = paths.root.appendingPathComponent("profiles", isDirectory: true)
        guard try directory(paths.root) != nil, try directory(parent) != nil else { return nil }
        return parent
    }

    private static func helper(_ paths: ManagedPaths, _ id: UUID) -> URL {
        paths.codexHome(id).appendingPathComponent("computer-use", isDirectory: true)
    }

    // Cheap enough for launch checks. A missing directory is normal before first use.
    static func refreshCount(paths: ManagedPaths, id: UUID) -> Int? {
        refreshDirectories(paths: paths, id: id)?.count
    }

    static func refreshDirectories(paths: ManagedPaths, id: UUID) -> Set<String>? {
        do {
            let folder = helper(paths, id)
            guard try profiles(paths) != nil, try directory(paths.profile(id)) != nil,
                  try directory(paths.codexHome(id)) != nil, try directory(folder) != nil else { return [] }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return Set(try names.filter { name in
                guard name.hasPrefix(".refresh-") else { return false }
                let entry = try info(folder.appendingPathComponent(name, isDirectory: false))
                return entry.map { $0.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) } ?? false
            })
        } catch { return nil }
    }

    static func scan(paths: ManagedPaths) async throws -> [Usage] {
        guard let parent = try profiles(paths) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        var results: [Usage] = []
        for name in names.sorted() {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: name), name == id.uuidString.lowercased() else { continue }
            do {
                results.append(try await measure(paths, id))
            } catch is CancellationError { throw CancellationError() }
            catch {
                results.append(Usage(id: id, bytes: nil, refreshes: nil, breakdown: [:], rootInode: nil, fingerprint: nil))
            }
        }
        return results.sorted { ($0.bytes ?? -1) > ($1.bytes ?? -1) }
    }

    private static func measure(_ paths: ManagedPaths, _ id: UUID) async throws -> Usage {
        let folder = paths.profile(id)
        guard try profiles(paths) != nil, let root = try directory(folder) else { throw StorageError.unsafeDirectory }
        let home = try directory(paths.codexHome(id))
        let data = try directory(paths.userData(id))
        let refreshes = refreshCount(paths: paths, id: id)
        var linkedFiles = Set<ino_t>()
        var incomplete = false
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [],
                        errorHandler: { _, _ in incomplete = true; return true }) else { throw StorageError.unsafeDirectory }
        var breakdown: [Category: Int64] = [:]
        var fingerprint = Hasher()
        fingerprint.combine(root.st_dev)
        fingerprint.combine(root.st_ctimespec.tv_sec)
        fingerprint.combine(root.st_ctimespec.tv_nsec)
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            guard let item = try info(file), item.st_dev == root.st_dev else {
                incomplete = true
                files.skipDescendants()
                continue
            }
            // Enumerate hidden files and app packages but never traverse nested symbolic links.
            fingerprint.combine(file.path)
            fingerprint.combine(item.st_ino)
            fingerprint.combine(item.st_size)
            fingerprint.combine(item.st_ctimespec.tv_sec)
            fingerprint.combine(item.st_ctimespec.tv_nsec)
            guard item.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { continue }
            if item.st_nlink > 1 && !linkedFiles.insert(item.st_ino).inserted { continue }
            // Match relative paths even if macOS canonicalizes /var to /private/var.
            let category = Category.classify(file.pathComponents.suffix(files.level))
            // st_blocks uses 512-byte units. APFS clones may still share data.
            breakdown[category, default: 0] += item.st_blocks * 512
        }
        let complete = !incomplete && home != nil && data != nil && refreshes != nil
        return Usage(id: id, bytes: incomplete ? nil : breakdown.values.reduce(0, +), refreshes: refreshes,
                     breakdown: incomplete ? [:] : breakdown, rootInode: root.st_ino, fingerprint: complete ? fingerprint.finalize() : nil)
    }

    // A CLI or a helper may still hold files even with the desktop closed.
    // Keep a known descriptor open as a positive control. An empty result,
    // incomplete scan or unavailable lsof must never authorize moving data.
    static func noOtherUsers(_ folder: URL) async -> Bool {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let scan = Process()
        scan.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        scan.arguments = ["-nP", "-Fpf", "+w", "-V", "+D", folder.path]
        scan.environment = ["LC_ALL": "C"]
        let output = Pipe()
        scan.standardOutput = output
        scan.standardError = output
        scan.standardInput = FileHandle.nullDevice
        do {
            try scan.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            scan.waitUntilExit()
            // macOS lsof 4.91 exits 1 if even one item under +D is idle. -V
            // distinguishes those expected misses from actual scan errors.
            guard scan.terminationReason == .exit else { return false }
            let idle = "lsof: no file use located: "
            var controls = Set(["p\(getpid())", "f\(fd)"])
            var foundIdle = false
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                if line.hasPrefix(idle), line.count > idle.count { foundIdle = true }
                else if controls.remove(String(line)) == nil { return false }
            }
            return controls.isEmpty && (scan.terminationStatus == 0 || (scan.terminationStatus == 1 && foundIdle))
        } catch { return false }
    }

    @MainActor
    static func trash(_ snapshot: Usage, paths: ManagedPaths, canRetire: (UUID) -> Bool,
                      unused: (URL) async -> Bool = noOtherUsers,
                      move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) async throws {
        let id = snapshot.id
        guard snapshot.complete, canRetire(id), try await measure(paths, id) == snapshot,
              await unused(paths.profile(id)),
              // A writer might finish and close its files while lsof is running.
              try await measure(paths, id) == snapshot,
              canRetire(id), try profiles(paths) != nil, try directory(paths.profile(id))?.st_ino == snapshot.rootInode else {
            throw StorageError.unsafeDirectory
        }
        try Task.checkCancellation()
        try move(paths.profile(id))
    }
}
