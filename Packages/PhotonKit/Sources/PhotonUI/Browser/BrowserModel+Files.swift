import AppKit
import PhotonCore
import PhotonIndex

// Rename and Move to Trash, which change users' files through `FileOperations`, and hidden folders, which
// change only the library. See docs/PLAN.md, under File operations and Hidden folders.
extension BrowserModel {
    // MARK: Hidden folders

    /// Hides a folder and everything below it, or shows it again. Leaving the folder showing if it's
    /// now hidden from view.
    public func setFolder(_ scope: BrowseScope, hidden: Bool) {
        Task {
            await library.setFolder(scope, hidden: hidden)
            if hidden, !settings.showsHiddenFolders {
                setNotice("“\(library.name(of: scope))” is hidden. View › Show Hidden Folders shows it.")
            }
            leaveHiddenFolder()
            reload(keepPosition: true)
        }
    }

    /// View › Show Hidden Folders.
    public func setShowsHiddenFolders(_ shows: Bool) {
        guard shows != settings.showsHiddenFolders else { return }
        settings.showsHiddenFolders = shows
        leaveHiddenFolder()
        reload(keepPosition: true)
    }

    public var showsHiddenFolders: Bool { settings.showsHiddenFolders }

    /// A hidden folder isn't somewhere to stay while hidden folders aren't shown. Goes up to the nearest
    /// folder that shows, or to All Items when the library root is hidden too.
    func leaveHiddenFolder() {
        guard !settings.showsHiddenFolders, var scope, library.isHidden(scope) else { return }
        while library.isHidden(scope), let parent = scope.parent(within: "") { scope = parent }
        open(!library.isHidden(scope) && library.contains(.folder(scope)) ? .folder(scope) : .allItems)
    }

    // MARK: Removing from the library

    /// Asks, then takes a drive (an empty path) or an added folder out of the library. Returns whether
    /// it did.
    @discardableResult
    func confirmRemoveFromLibrary(_ scope: BrowseScope) async -> Bool {
        let detail = """
            Its photos and videos leave Photon, along with their thumbnails. The files themselves aren't touched.

            Favorites, albums, tags and rotations are remembered, and come back if you add it again.
            """
        guard NamePrompt.confirm(
            "Remove “\(library.name(of: scope))” from the library?", message: detail, action: "Remove")
        else { return false }
        return await removeFromLibrary(scope)
    }

    func removeFromLibrary(_ scope: BrowseScope) async -> Bool {
        guard await library.removeFromLibrary(scope) else { return false }
        if let source, !library.contains(source) {
            if library.folders.isEmpty { open(.allItems) } else { leaveVanishedFolder() }
        } else {
            reload(keepPosition: true)
        }
        return true
    }

    // MARK: Rename

    /// Rename acts on one item: the viewer's photo, or else the current item.
    var renameRow: Int? {
        if isViewerOpen { return viewerRow }
        let rows = actionRows
        return rows.count == 1 ? rows.first : nil
    }

    /// Whether the file operations can work on what's showing: the folder's volume, or for a source
    /// spanning volumes, any volume that can be written. Each file is checked again when it's changed.
    public var canModifyFiles: Bool {
        guard let source else { return false }
        if let scope = source.folder { return library.volumeAccess[scope.volume]?.canModifyFiles == true }
        return library.volumeAccess.values.contains { $0.canModifyFiles }
    }

    public var canRename: Bool { _ = actionStateToken; return canModifyFiles && renameRow != nil }
    public var canMoveToTrash: Bool { _ = actionStateToken; return canModifyFiles && hasActionItems }

    /// Cmd-Shift-R: asks for a new name, and renames the file.
    public func renameActionItem() {
        guard canModifyFiles, let row = renameRow, row < result.count else { return }
        let instance = FileInstanceID(rawValue: result.instanceIDs[row])
        let store = library.store
        let operations = library.fileOperations
        Task {
            guard let file = try? await store.browseRows(instances: [instance.rawValue]).first else { return }
            guard let typed = NamePrompt.ask(
                "Rename", message: "Enter a new name for “\(file.path.name)”.", initial: file.path.name,
                action: "Rename", selecting: FileOperations.baseLength(of: file.path.name))
            else { return }
            do {
                let name = try FileOperations.validate(typed, for: file.path, kind: file.kind)
                guard name != file.path.name else { return }
                let renamed = try await operations.rename(instance, to: name)
                if renamed.count > 1 { setNotice("Renamed \(renamed.count) files that belong together.") }
            } catch {
                setNotice("“\(file.path.name)” couldn't be renamed. \(error.localizedDescription)")
            }
            await filesDidChange()
        }
    }

    // MARK: Move to Trash

    /// Cmd-Delete. A collapsed RAW+JPEG or Live Photo goes with the rest of its pair, because its tile is
    /// one picture. A collapsed similar scene is only its cover, the photo that shows.
    public func moveActionItemsToTrash() {
        let rows = actionRows
        guard canModifyFiles, !rows.isEmpty else { return }
        let count = rows.count
        if settings.confirmsMoveToTrash {
            let alert = NSAlert()
            alert.messageText = count == 1
                ? "Move this item to the Trash?" : "Move \(count.formatted()) items to the Trash?"
            alert.informativeText = "You can put them back from the Trash in Finder."
            alert.addButton(withTitle: "Move to Trash")
            alert.addButton(withTitle: "Cancel")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on { settings.confirmsMoveToTrash = false }
        }
        let pairFlags: BrowseResult.Flags = [.livePhoto, .rawPair]
        var ids: [FileInstanceID] = []
        var companions = Set<FileInstanceID>()
        for row in rows where row < result.count {
            let id = FileInstanceID(rawValue: result.instanceIDs[row])
            ids.append(id)
            let flags = result.flags[row]
            if !flags.isDisjoint(with: pairFlags), !flags.contains(.openStack) { companions.insert(id) }
        }
        let operations = library.fileOperations
        let files = ids
        let pairs = companions
        if ids.count >= 200 { setNotice("Moving \(ids.count.formatted()) items to the Trash…", clears: false) }
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                await operations.moveToTrash(files, companions: pairs)
            }.value
            if let (_, error) = report.failures.first {
                let failed = report.failures.count
                setNotice(
                    (failed == 1 ? "1 item" : "\(failed.formatted()) items")
                        + " couldn't be moved to the Trash. \(error.localizedDescription)")
            } else if report.trashed.count > 1 {
                setNotice("Moved \(report.trashed.count.formatted()) files to the Trash.")
            } else {
                notice = nil
            }
            await filesDidChange()
        }
    }

    /// The library changed under the result. The query keeps the place, so a trashed tile hands the
    /// current item to its neighbor, in the viewer too.
    private func filesDidChange() async {
        organizationVersion += 1
        await library.filesDidChange()
        reload(keepPosition: true, holdsOrder: true)
        if isViewerOpen, let row = viewerRow { viewerDidSettle(row: row) }
    }
}

extension FileOperations {
    /// How much of a name to select for editing: all but its extension, as Finder does.
    static func baseLength(of name: String) -> Int {
        let ext = RelativePath(directory: "", name: name).fileExtension
        return (ext.isEmpty ? name : String(name.dropLast(ext.count + 1))).utf16.count
    }
}
