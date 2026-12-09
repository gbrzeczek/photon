import Darwin
import Foundation
import PhotonCore

/// Why a rename or a move to the Trash didn't happen. Nothing changed on disk when one is thrown.
public enum FileOperationError: Error, Equatable, Sendable, LocalizedError {
    case offline
    case readOnly
    case invalidName(String)
    /// Another file in the folder has this name.
    case nameTaken(String)
    /// The file isn't what the library recorded, so it may not be what the user saw.
    case changedOnDisk
    case missing
    case system(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .offline: "Its drive is offline."
        case .readOnly: "Its drive is read-only."
        case .invalidName(let reason): reason
        case .nameTaken(let name): "“\(name)” is already taken. Choose a different name."
        case .changedOnDisk: "The file changed since Photon last read it. Try again after it's been read."
        case .missing: "The file is no longer there."
        case .system(let code): String(cString: strerror(code))
        }
    }
}

/// What a move to the Trash did, file by file.
public struct TrashReport: Sendable {
    public var trashed: [FileInstanceID] = []
    public var failures: [(FileInstanceID, FileOperationError)] = []
    public init() {}
}

/// The one layer that changes users' files: rename, and Move to Trash. Both are only ever what the user
/// asked for, and both check that the volume can be written first. Originals are never changed otherwise,
/// and nothing is ever deleted outright: a file that can't go to the Trash stays where it is.
///
/// Every change runs through the volume's I/O scheduler, off the main thread, and the library is updated
/// only once the disk has changed.
public final class FileOperations: Sendable {
    private let store: LibraryStore
    private let indexer: LibraryIndexer
    private let trash: @Sendable (URL) throws -> Void

    /// - Parameter trash: Moves one file to the Trash. Tests move it somewhere of their own, so that
    ///   nothing they make lands in the user's Trash.
    public init(
        store: LibraryStore, indexer: LibraryIndexer,
        trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) {
        self.store = store
        self.indexer = indexer
        self.trash = trash
    }

    // MARK: Rename

    /// Checks a name typed for `original`, and returns it trimmed. The extension may change only to one
    /// of the same kind, because anything else would leave the library.
    public static func validate(_ name: String, for original: RelativePath, kind: MediaKind) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw FileOperationError.invalidName("A name can't be empty.") }
        guard !name.contains("/"), !name.contains(":"), !name.contains("\0") else {
            throw FileOperationError.invalidName("A name can't contain “/” or “:”.")
        }
        guard !name.hasPrefix(".") else {
            throw FileOperationError.invalidName("A name can't begin with a period, which would hide the file.")
        }
        guard name.utf8.count <= 255 else { throw FileOperationError.invalidName("That name is too long.") }
        let ext = RelativePath(directory: "", name: name).fileExtension
        guard MediaKind(fileExtension: ext) == kind else {
            let wanted = original.fileExtension
            throw FileOperationError.invalidName(
                "Keep the extension “.\(wanted)”, or Photon won't be able to show the file.")
        }
        return name
    }

    /// Renames one file. The other files of its RAW+JPEG or Live Photo pair, which share its name in the
    /// same folder, take the new name too, each keeping its own extension, so they stay paired. Either
    /// every file is renamed, or none is.
    ///
    /// - Returns: The renamed files, with their new paths.
    @discardableResult
    public func rename(_ id: FileInstanceID, to newName: String) async throws -> [FileInstance] {
        guard let instance = try await store.fileInstances([id]).first else { throw FileOperationError.missing }
        let scheduler = try writableScheduler(instance.volumeID)
        guard newName != instance.path.name else { return [] }

        let oldBase = Self.base(of: instance.path.name)
        let newBase = Self.base(of: newName)
        var plan = [(instance, RelativePath(directory: instance.path.directory, name: newName))]
        if oldBase != newBase {
            for companion in try await store.pairCompanions(of: id)
            where Self.base(of: companion.path.name).lowercased() == oldBase.lowercased() {
                let ext = companion.path.fileExtension
                let target = ext.isEmpty ? newBase : newBase + "." + ext
                plan.append((companion, RelativePath(directory: companion.path.directory, name: target)))
            }
        }

        var done: [(FileInstance, RelativePath)] = []
        do {
            for (file, target) in plan {
                try await scheduler.modify(file.path, priority: .visible) {
                    try Self.checkUnchanged(file, scheduler: scheduler)
                    try Self.move(file.path, to: target, scheduler: scheduler)
                }
                done.append((file, target))
            }
        } catch {
            // Put back what moved, so a pair is never left half renamed.
            for (file, target) in done.reversed() {
                _ = try? await scheduler.modify(target, priority: .visible) {
                    try Self.move(target, to: file.path, scheduler: scheduler)
                }
            }
            throw Self.wrap(error)
        }

        for (file, target) in done { try await store.recordRename(file.id, to: target.name) }
        // Pairs are found by name, so a new name can make or break one.
        try await store.pairStacks(volume: instance.volumeID)
        return done.map { file, target in
            var renamed = file
            renamed.path = target
            return renamed
        }
    }

    // MARK: Trash

    /// Moves files to the Trash, through Finder's own mechanism, so they can be put back. A file that
    /// can't go stays where it is, and the report says why. With `companions`, the other files of each
    /// one's pair go too.
    public func moveToTrash(_ ids: [FileInstanceID], companions: Set<FileInstanceID> = []) async -> TrashReport {
        var report = TrashReport()
        var files = (try? await store.fileInstances(ids)) ?? []
        var seen = Set(files.map(\.id))
        for id in ids where companions.contains(id) {
            for companion in (try? await store.pairCompanions(of: id)) ?? [] where seen.insert(companion.id).inserted {
                files.append(companion)
            }
        }
        for id in ids where !files.contains(where: { $0.id == id }) {
            report.failures.append((id, .missing))
        }

        let trash = trash
        var volumes = Set<VolumeID>()
        for file in files {
            if Task.isCancelled { break }
            do {
                let scheduler = try writableScheduler(file.volumeID)
                try await scheduler.modify(file.path, priority: .visible) {
                    try Self.checkUnchanged(file, scheduler: scheduler)
                    let url = URL(fileURLWithPath: scheduler.absolute(file.path.string))
                    try trash(url)
                }
                report.trashed.append(file.id)
                volumes.insert(file.volumeID)
            } catch {
                report.failures.append((file.id, Self.wrap(error)))
            }
        }
        try? await store.recordRemoval(report.trashed)
        for volume in volumes { _ = try? await store.pairStacks(volume: volume) }
        return report
    }

    // MARK: Helpers

    private func writableScheduler(_ volume: VolumeID) throws -> VolumeIOScheduler {
        switch indexer.access(to: volume) {
        case .offline: throw FileOperationError.offline
        case .readOnly: throw FileOperationError.readOnly
        case .writable: break
        }
        guard let scheduler = indexer.scheduler(for: volume) else { throw FileOperationError.offline }
        return scheduler
    }

    /// The name without its extension.
    static func base(of name: String) -> String {
        let ext = RelativePath(directory: "", name: name).fileExtension
        return ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
    }

    /// The file must be what the library recorded. Called on the I/O thread.
    private static func checkUnchanged(_ file: FileInstance, scheduler: VolumeIOScheduler) throws {
        var info = stat()
        guard lstat(scheduler.absolute(file.path.string), &info) == 0 else {
            let code = errno
            throw code == ENOENT || code == ENOTDIR ? FileOperationError.missing : FileOperationError.system(code: code)
        }
        let modified = FileTimestamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        guard info.st_size == file.size, modified == file.modifiedTime else { throw FileOperationError.changedOnDisk }
    }

    /// Renames without ever replacing another file. Called on the I/O thread.
    private static func move(_ from: RelativePath, to: RelativePath, scheduler: VolumeIOScheduler) throws {
        let source = scheduler.absolute(from.string)
        let target = scheduler.absolute(to.string)
        if renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        switch code {
        case EEXIST:
            // On a case-insensitive volume, a change of case alone names the same file.
            guard isSameFile(source, target) else { throw FileOperationError.nameTaken(to.name) }
        case ENOTSUP, EINVAL:
            // A file system without exclusive renames. Checked first, then renamed.
            var info = stat()
            if lstat(target, &info) == 0, !isSameFile(source, target) { throw FileOperationError.nameTaken(to.name) }
        default:
            throw code == ENOENT ? FileOperationError.missing : FileOperationError.system(code: code)
        }
        guard Darwin.rename(source, target) == 0 else { throw FileOperationError.system(code: errno) }
    }

    private static func isSameFile(_ a: String, _ b: String) -> Bool {
        var first = stat()
        var second = stat()
        guard lstat(a, &first) == 0, lstat(b, &second) == 0 else { return false }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    private static func wrap(_ error: any Error) -> FileOperationError {
        switch error {
        case let error as FileOperationError: return error
        case VolumeIOError.volumeUnavailable: return .offline
        case VolumeIOError.notFound: return .missing
        case VolumeIOError.system(_, let code): return .system(code: code)
        case let error as CocoaError where error.code == .fileWriteVolumeReadOnly: return .readOnly
        case let error as CocoaError where error.code == .fileNoSuchFile: return .missing
        case let error as NSError where error.domain == NSPOSIXErrorDomain: return .system(code: Int32(error.code))
        case let error as CocoaError:
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
                underlying.domain == NSPOSIXErrorDomain
            {
                return .system(code: Int32(underlying.code))
            }
            return .system(code: EIO)
        default: return .system(code: EIO)
        }
    }
}
