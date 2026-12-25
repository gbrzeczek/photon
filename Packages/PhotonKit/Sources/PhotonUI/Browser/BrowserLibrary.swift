import AppKit
import Foundation
import Observation
import PhotonCore
import PhotonIndex
import PhotonMedia
import PhotonVideo

/// The library and everything that works on it, for one app window. Everything it awaits runs off the
/// main thread.
@MainActor
@Observable
public final class BrowserLibrary {
    public private(set) var folders: [BrowseFolder] = []
    /// Manual and smart albums, by name, for the sidebar and the Add to Album menu.
    public private(set) var albums: [Album] = []
    public private(set) var tags: [Tag] = []
    /// Folders open in the sidebar's tree, kept in the library so the tree comes back as it was.
    public private(set) var expandedFolders: Set<BrowseScope> = []
    /// Folders the user hid. Their files leave every source unless Show Hidden Folders is on.
    public private(set) var hiddenFolders: Set<BrowseScope> = []
    public private(set) var volumes: [VolumeSummary] = []
    public private(set) var onlineVolumes: Set<VolumeID> = []
    /// What can be done with each online volume's files. Anything not here is offline.
    public private(set) var volumeAccess: [VolumeID: VolumeAccess] = [:]
    /// Online volumes the Eject command can act on.
    public private(set) var ejectableVolumes: Set<VolumeID> = []
    /// Something about a connected drive that stays true for as long as it's connected.
    public private(set) var volumeNotice: String?
    /// Volumes whose folders macOS wouldn't let Photon list, at the last scan. Usually removable-volume
    /// access that was refused, which only the user can change, in System Settings.
    public private(set) var deniedVolumes: Set<VolumeID> = []
    public private(set) var isIndexing = false
    /// Files are being found and read, so what the rows sort by is still changing.
    var isReadingFiles: Bool { isIndexing || !rescanTasks.isEmpty }
    /// The library's folders have been read once, so an empty list really means none.
    public private(set) var hasLoadedFolders = false
    public private(set) var activity = ""
    public private(set) var lastError: String?

    @ObservationIgnored let store: LibraryStore
    @ObservationIgnored let indexer: LibraryIndexer
    @ObservationIgnored let generator: ThumbnailGenerator
    @ObservationIgnored let loader: ThumbnailLoader
    @ObservationIgnored let scenes: SceneAnalyzer
    @ObservationIgnored let originals: OriginalReader
    @ObservationIgnored let pasteboard: MediaPasteboard
    @ObservationIgnored let videoEngines = VideoEngines.standard
    /// Rename and Move to Trash, the only changes Photon makes to users' files.
    @ObservationIgnored let fileOperations: FileOperations
    @ObservationIgnored private var hasLoadedExpansion = false
    /// Which refresh started last, and which one's folders are showing.
    @ObservationIgnored private var refreshesStarted = 0
    @ObservationIgnored private var refreshShown = 0
    @ObservationIgnored private var progressRefresh: Task<Void, Never>?
    /// How often the sidebar may be read again while indexing changes it.
    private static let progressRefreshInterval: Duration = .milliseconds(500)
    /// Tree and hidden-folder writes, one after another, so the library ends as the sidebar does.
    @ObservationIgnored private var folderWrites: Task<Void, Never>?
    @ObservationIgnored private let packs: ThumbnailPackStore
    @ObservationIgnored private var reclaiming: Task<Void, Never>?
    @ObservationIgnored private var monitor: VolumeEventMonitor?
    @ObservationIgnored private var backgroundTasks: [VolumeID: Task<Void, Never>] = [:]
    @ObservationIgnored private var rescanTasks: [VolumeID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sceneTask: Task<Void, Never>?
    /// Thumbnails finished during a scene run, so there may be more to analyze.
    @ObservationIgnored private var analyzesAgain = false
    @ObservationIgnored private var hasGroupedScenes = false
    /// Settings' Stack Similar Photos. Off by default here, so tests and tools opt in.
    @ObservationIgnored private var findsSimilarScenes: Bool
    /// Rescans that stopped for Add Folder, to start again when it's done.
    @ObservationIgnored private var interruptedRescans: [VolumeID: MountedVolume] = [:]
    @ObservationIgnored private var isConnecting = false
    @ObservationIgnored private var connectsAgain = false
    @ObservationIgnored private let ejector: VolumeEjector
    /// Tells the browser that the library changed. It decides how often to look.
    @ObservationIgnored var onContentChanged: (() -> Void)?
    /// The last run reading files ended, whether or not it finished, so what the rows sort by has settled.
    @ObservationIgnored var onFilesSettled: (() -> Void)?
    /// A volume came online or went away. The rows are the same, but what they can do isn't.
    @ObservationIgnored var onVolumesChanged: (() -> Void)?
    /// Something worth a line in the status bar for a moment.
    @ObservationIgnored var onNotice: ((String) -> Void)?

    /// Must run off the main thread, because it opens the database.
    public nonisolated static func open(url: URL?) throws -> LibraryHandle {
        LibraryHandle(store: try LibraryStore(url: url ?? LibraryStore.defaultURL()))
    }

    /// What the app reads with. A writable external drive is fine, because Photon writes nothing to it.
    public static var defaultOptions: IndexOptions {
        var options = IndexOptions()
        options.requiresReadOnlyExternal = false
        return options
    }

    /// - Parameters:
    ///   - ejectScope: Stays at disk images unless this is the app using its real library, so that
    ///     nothing but the user's own click can reach a real drive.
    ///   - options: For tests, which inject failures here.
    public init(
        _ handle: LibraryHandle, ejectScope: EjectScope = .diskImagesOnly, options: IndexOptions = defaultOptions,
        thumbnailCacheByteLimit: Int64? = nil, findsSimilarScenes: Bool = false
    ) {
        self.findsSimilarScenes = findsSimilarScenes
        let store = handle.store
        self.store = store
        ejector = VolumeEjector(scope: ejectScope)
        let indexer = LibraryIndexer(store: store, extractor: StandardMetadataReader(), options: options)
        self.indexer = indexer
        fileOperations = FileOperations(store: store, indexer: indexer)
        var packOptions = ThumbnailPackOptions()
        if let thumbnailCacheByteLimit { packOptions.cacheByteLimit = thumbnailCacheByteLimit }
        let packs = ThumbnailPackStore(store: store, options: packOptions)
        self.packs = packs
        let generator = ThumbnailGenerator(
            store: store, packs: packs, scheduler: { indexer.scheduler(for: $0) }, video: StandardVideoThumbnailer())
        self.generator = generator
        scenes = SceneAnalyzer(store: store, packs: packs)
        let loader = ThumbnailLoader(store: store, packs: packs, generator: generator, cache: ThumbnailMemoryCache())
        self.loader = loader
        let originals = OriginalReader(store: store, scheduler: { indexer.scheduler(for: $0) })
        self.originals = originals
        pasteboard = MediaPasteboard { file, type in
            // An offline photo still has its stored thumbnail, which is better than nothing to paste.
            let bytes = try? await originals.read(file.instance, priority: .visible)
            return await PasteboardImage.offPool {
                guard let data = bytes ?? loader.storedThumbnailBlocking(asset: file.asset) else { return nil }
                return PasteboardImage.encode(data, as: type, quarterTurns: file.quarterTurns)
            }
        }
        indexer.setChangeHandler { [weak self] in
            Task { @MainActor in await self?.connectVolumes() }
        }
        monitor = VolumeEventMonitor(
            center: NSWorkspace.shared.notificationCenter,
            willUnmount: { indexer.volumeWillUnmount(mountPoint: $0) },
            didUnmount: { [weak self] path in
                indexer.volumeDidUnmount(mountPoint: path)
                // A clone isn't connected, so its unmount reaches nothing else.
                Task { @MainActor in await self?.connectVolumes() }
            },
            didMount: { [weak self] _ in
                Task { @MainActor in await self?.connectVolumes() }
            },
            didRename: { [weak self] old, _ in
                indexer.volumeDidRename(from: old)
                Task { @MainActor in await self?.connectVolumes() }
            })
    }

    /// Connects known volumes that are mounted, rescans them, and carries on with any thumbnails they're
    /// missing.
    public func start() async {
        // Loading libmpv opens 13 dylibs, which the main thread mustn't wait for when the first video
        // tile or the viewer asks whether the fallback is there.
        Task.detached(priority: .utility) { _ = MpvEngine.isAvailable }
        await refresh()
        await connectVolumes()
        // Thumbnails stored earlier can be analyzed with every volume offline. It waits a little, so
        // the first screen has the machine to itself.
        Task {
            try? await Task.sleep(for: .seconds(3))
            startSceneAnalysis()
            // Anything the last run removed and quit before freeing. Usually there's nothing to do.
            await reclaimSpace()
        }
    }

    // MARK: Storage

    /// What the library takes on the internal disk. Nil if the library can't say.
    nonisolated func storageReport() async -> StorageReport? {
        guard let usage = try? await store.storageUsage(), let packBytes = try? await packs.cacheByteCount()
        else { return nil }
        return StorageReport(usage: usage, packBytes: packBytes, databaseBytes: await store.databaseByteCount())
    }

    /// Removes stored thumbnails for a drive or a folder, or for everything, and frees their space. Tiles
    /// keep the pictures they have in memory, and make new ones as they're needed while the drive is
    /// connected.
    func removeThumbnails(in scope: BrowseScope?, tiers: Set<ThumbnailTier>) async {
        do {
            try await store.removeThumbnails(in: scope, tiers: tiers)
            await reclaimSpace()
        } catch {
            onNotice?("The thumbnails couldn't be removed. \(error.localizedDescription)")
        }
    }

    /// Gives removed thumbnails' bytes back to the disk, off the main thread, one run at a time.
    func reclaimSpace() async {
        let previous = reclaiming
        let packs = packs
        let store = store
        let task = Task.detached(priority: .utility) {
            await previous?.value
            // What fails here is only space, and the next run frees it.
            try? await packs.compact()
            try? await store.reclaimDatabaseSpace()
        }
        reclaiming = task
        await task.value
    }

    /// Takes a drive (an empty path) or an added folder out of the library, connected or not. No file on
    /// the drive changes. Returns false if it couldn't be, with the reason shown as a notice.
    func removeFromLibrary(_ scope: BrowseScope) async -> Bool {
        // The same flag as Add Folder, so neither can start during the other.
        guard !isIndexing else {
            onNotice?("Photon is adding a folder. Try again when it's done.")
            return false
        }
        isIndexing = true
        defer { isIndexing = false }
        lastError = nil
        let volume = scope.volume
        let name = name(of: scope)
        activity = "Removing “\(name)”…"
        defer { activity = "" }

        // A connection under way could add the volume again as a new one. Mount events wait their turn.
        while isConnecting { try? await Task.sleep(for: .milliseconds(20)) }
        isConnecting = true
        for tasks in [rescanTasks, backgroundTasks] {
            tasks[volume]?.cancel()
            await tasks[volume]?.value
        }
        let interrupted = interruptedRescans.removeValue(forKey: volume)
        await folderWrites?.value

        var removal: LibraryRemoval?
        do {
            removal = try await store.removeFromLibrary(scope)
        } catch {
            onNotice?("“\(name)” couldn't be removed. \(error.localizedDescription)")
        }
        if removal?.removedVolume == true {
            indexer.forget(volume)
            deniedVolumes.remove(volume)
        }
        if removal != nil {
            expandedFolders = (try? await store.expandedFolders()) ?? expandedFolders
            hiddenFolders = (try? await store.hiddenFolders()) ?? hiddenFolders
            await refresh()
        }
        isConnecting = false
        if connectsAgain { Task { await connectVolumes() } }
        refreshVolumes()

        // What was stopped on a volume that's still here carries on.
        if removal?.removedVolume != true {
            if let interrupted {
                startRescan(volume, mount: interrupted)
            } else if onlineVolumes.contains(volume) {
                startThumbnails(volume)
            }
        }
        guard removal != nil else { return false }
        // Scenes may have lost members.
        hasGroupedScenes = false
        startSceneAnalysis()
        onNotice?("“\(name)” was removed from the library. Its files weren't changed.")
        Task { await reclaimSpace() }
        return true
    }

    /// Settings changed the limit. A lower one evicts at once, off the main thread, and this returns when
    /// it's done.
    func setThumbnailCacheByteLimit(_ limit: Int64) async {
        let packs = packs
        packs.setCacheByteLimit(limit)
        await Task.detached(priority: .utility) { try? await packs.enforceLimit() }.value
    }

    /// What the viewer plays a video from. Nil when its volume is offline. Reads the library only.
    nonisolated func videoSource(_ instance: FileInstanceID) async -> VideoSource? {
        guard let row = try? await store.browseRows(instances: [instance.rawValue]).first,
            let scheduler = indexer.scheduler(for: row.volumeID)
        else { return nil }
        return VideoSource(path: row.path, size: row.size, modifiedTime: row.modifiedTime, scheduler: scheduler)
    }

    /// What a Live Photo's motion plays from, given its still. Nil when it isn't one, or its volume is
    /// offline. Reads the library only.
    nonisolated func livePhotoMotionSource(_ still: FileInstanceID) async -> VideoSource? {
        guard let motion = try? await store.livePhotoMotion(of: still),
            let scheduler = indexer.scheduler(for: motion.volumeID)
        else { return nil }
        return VideoSource(motion, scheduler: scheduler)
    }

    /// Runs one at a time, however many mount events arrive. One that arrives during a run gets one more.
    private func connectVolumes() async {
        guard !isConnecting else {
            connectsAgain = true
            return
        }
        isConnecting = true
        defer { isConnecting = false }
        repeat {
            connectsAgain = false
            if let report = try? await indexer.connectKnownVolumes() {
                setVolumeNotice(duplicates: report.duplicateNames)
                for connection in report.connections where indexer.access(to: connection.volume) != .offline {
                    if connection.isNew {
                        startRescan(connection.volume, mount: connection.mount)
                    } else if rescanTasks[connection.volume] == nil {
                        startThumbnails(connection.volume)
                    }
                }
            }
            refreshVolumes()
        } while connectsAgain
    }

    private func setVolumeNotice(duplicates: [String]) {
        let notice = duplicates.first.map { "A copy of “\($0)” is connected. Photon is using the original." }
        if notice != volumeNotice { volumeNotice = notice }
    }

    private func refreshVolumes() {
        var access: [VolumeID: VolumeAccess] = [:]
        var ejectable: Set<VolumeID> = []
        for volume in indexer.onlineVolumes().values {
            access[volume] = indexer.access(to: volume)
            if let mount = indexer.mount(of: volume), ejector.canEject(mount) { ejectable.insert(volume) }
        }
        guard access != volumeAccess || ejectable != ejectableVolumes else { return }
        volumeAccess = access
        ejectableVolumes = ejectable
        onlineVolumes = Set(access.keys)
        onVolumesChanged?()
    }

    /// What changed while a volume was away. An unchanged rescan lists directories and opens no files.
    private func startRescan(_ volume: VolumeID, mount: MountedVolume) {
        guard rescanTasks[volume] == nil else { return }
        let indexer = indexer
        rescanTasks[volume] = Task {
            let report = try? await indexer.rescan(mount: mount) { progress in
                guard case .processing(let processed) = progress else { return }
                Task { @MainActor in
                    guard !self.isIndexing else { return }
                    self.activity = "Read \(processed) files…"
                    self.onContentChanged?()
                }
            }
            rescanTasks[volume] = nil
            defer { filesMayHaveSettled() }
            if !isIndexing { activity = "" }
            switch report?.outcome {
            case .cancelled:
                interruptedRescans[volume] = mount
                return
            case .volumeFailing:
                onNotice?("“\(mount.name)” isn't responding. Photon will try again when it's reconnected.")
                return
            case .volumeOffline, nil:
                return
            case .completed:
                break
            }
            if let report { noteAccess(report) }
            await refresh()
            if let scan = report?.scan, scan.added + scan.modified + scan.removed > 0 || report?.processed != 0 {
                onContentChanged?()
            }
            startThumbnails(volume)
        }
    }

    // MARK: Eject

    /// The user's Eject command. Failing is normal, because another app may be using the volume, and then
    /// nothing has changed.
    public func eject(_ volume: VolumeID) {
        guard ejectableVolumes.contains(volume) else { return }
        let name = name(of: volume)
        let indexer = indexer
        let ejector = ejector
        Task {
            do {
                try await indexer.eject(volume, using: ejector)
                onNotice?("“\(name)” was ejected. It can be browsed from stored thumbnails.")
            } catch {
                onNotice?("“\(name)” couldn't be ejected. \(error.localizedDescription)")
            }
            refreshVolumes()
        }
    }

    public func name(of volume: VolumeID) -> String {
        volumes.first { $0.volume.id == volume }?.volume.name ?? "Volume"
    }

    /// A folder's own name, or the volume's at its root.
    func name(of scope: BrowseScope) -> String {
        scope.path.split(separator: "/").last.map(String.init) ?? name(of: scope.volume)
    }

    private func refresh() async {
        refreshesStarted += 1
        let turn = refreshesStarted
        do {
            let summaries = try await store.volumeSummaries()
            let found = try await store.folders()
            // Refreshes can overlap and finish out of order. An older one would take back folders that a
            // newer one has already shown.
            if turn > refreshShown {
                refreshShown = turn
                // Assigned only when they differ, because each assignment rebuilds the sidebar.
                if summaries != volumes { volumes = summaries }
                if found != folders { folders = found }
            }
            if !hasLoadedFolders { hasLoadedFolders = true }
            if !hasLoadedExpansion {
                hasLoadedExpansion = true
                expandedFolders = try await store.expandedFolders()
                hiddenFolders = try await store.hiddenFolders()
            }
            await refreshOrganization()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Albums and tags, after a change to them.
    public func refreshOrganization() async {
        let foundAlbums = (try? await store.albums()) ?? albums
        if foundAlbums != albums { albums = foundAlbums }
        let foundTags = (try? await store.tags()) ?? tags
        if foundTags != tags { tags = foundTags }
    }

    /// Opens or closes a folder in the sidebar's tree. Shown at once, and saved behind it.
    public func setFolder(_ scope: BrowseScope, expanded: Bool) {
        guard expanded != expandedFolders.contains(scope) else { return }
        if expanded { expandedFolders.insert(scope) } else { expandedFolders.remove(scope) }
        let store = store
        writeFolders { try? await store.setFolder(scope, expanded: expanded) }
    }

    /// The last folder write, which finishes after every one before it.
    var folderWritesForTesting: Task<Void, Never>? { folderWrites }

    /// Runs after every folder write before it. Separate tasks could land in any order, and opening
    /// then closing a folder quickly would save it open.
    @discardableResult
    private func writeFolders(_ write: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = folderWrites
        let task = Task {
            await previous?.value
            await write()
        }
        folderWrites = task
        return task
    }

    /// Hides a folder, with everything below it, or shows it again. Shown at once, and saved behind it.
    public func setFolder(_ scope: BrowseScope, hidden: Bool) async {
        guard hidden != hiddenFolders.contains(scope) else { return }
        if hidden { hiddenFolders.insert(scope) } else { hiddenFolders.remove(scope) }
        let store = store
        await writeFolders { try? await store.setFolder(scope, hidden: hidden) }.value
    }

    /// Whether `scope` is hidden, or inside a hidden folder.
    public func isHidden(_ scope: BrowseScope) -> Bool {
        hiddenFolders.contains { $0.contains(scope) }
    }

    /// Photon renamed or trashed files. The sidebar may have lost a folder.
    func filesDidChange() async {
        await refresh()
    }

    /// Opens the folders above `scope`, from its library root down, so the tree shows it. The folder
    /// itself stays as it was.
    public func revealInTree(_ scope: BrowseScope) {
        let roots = folders.filter {
            $0.isRoot && $0.volume == scope.volume
                && ($0.path.isEmpty || scope.path == $0.path || scope.path.hasPrefix($0.path + "/"))
        }
        // The innermost, if one added folder is inside another.
        guard let root = roots.max(by: { $0.path.count < $1.path.count }) else { return }
        var path = root.path
        for component in scope.path.dropFirst(root.path.count).split(separator: "/") {
            setFolder(BrowseScope(volume: scope.volume, path: path), expanded: true)
            path = path.isEmpty ? String(component) : path + "/" + component
        }
    }

    /// Whether a source still exists. An offline folder is still in the library.
    public func contains(_ source: BrowseSource) -> Bool {
        switch source {
        case .folder(let scope): folders.contains { $0.volume == scope.volume && $0.path == scope.path }
        case .allItems, .favorites: true
        case .album(let id): albums.contains { $0.id == id }
        case .tag(let id): tags.contains { $0.id == id }
        }
    }

    public func createAlbum(named name: String, query: SmartQuery? = nil) async throws -> AlbumID {
        let album = try await store.createAlbum(name: name, query: query)
        await refreshOrganization()
        return album
    }

    public func addFolder(_ folder: URL) {
        guard !isIndexing else { return }
        isIndexing = true
        lastError = nil
        activity = "Reading folders…"
        Task {
            defer {
                isIndexing = false
                filesMayHaveSettled()
            }
            // One run at a time on a volume. Pending work is stored, so the next run picks it up.
            for task in rescanTasks.values { task.cancel() }
            for task in rescanTasks.values { await task.value }
            // Adding a folder that was hidden shows it again. One inside a hidden folder stays hidden with it.
            let scope = try? await indexer.scope(of: folder.path)
            if let scope { await setFolder(scope, hidden: false) }
            do {
                // At most one update per directory or batch, so the hop to the main actor is bounded.
                let report = try await indexer.index(path: folder.path) { progress in
                    Task { @MainActor in self.show(progress) }
                }
                activity = Self.describe(report)
                noteAccess(report)
                await refresh()
                refreshVolumes()
                onContentChanged?()
                if let scope, isHidden(scope) {
                    onNotice?("“\(name(of: scope))” is in a hidden folder. View › Show Hidden Folders shows it.")
                }
                if let volume = report.volumeID { startThumbnails(volume) }
            } catch {
                activity = ""
                lastError = error.localizedDescription
                await refresh()
            }
            let interrupted = interruptedRescans
            interruptedRescans.removeAll()
            for (volume, mount) in interrupted { startRescan(volume, mount: mount) }
        }
    }

    /// Stands in for a run of Add Folder, starting or ending, with no files to read.
    func setIndexingForTesting(_ indexing: Bool) {
        isIndexing = indexing
        filesMayHaveSettled()
    }

    private func filesMayHaveSettled() {
        if !isReadingFiles { onFilesSettled?() }
    }

    private func noteAccess(_ report: IndexReport) {
        guard report.outcome == .completed, let volume = report.volumeID else { return }
        let denied = report.scan.isRootDenied
        guard denied != deniedVolumes.contains(volume) else { return }
        if denied { deniedVolumes.insert(volume) } else { deniedVolumes.remove(volume) }
    }

    private func show(_ progress: IndexProgress) {
        guard isIndexing else { return }
        switch progress {
        case .scanning(let report):
            activity = "Found \(report.added + report.modified + report.unchanged) files…"
        case .processing(let processed):
            activity = "Read \(processed) files…"
        }
        refreshForProgress()
        onContentChanged?()
    }

    /// Progress comes with every directory, far more often than the sidebar needs to change.
    private func refreshForProgress() {
        guard progressRefresh == nil else { return }
        progressRefresh = Task {
            await refresh()
            try? await Task.sleep(for: Self.progressRefreshInterval)
            progressRefresh = nil
        }
    }

    private func startThumbnails(_ volume: VolumeID) {
        guard backgroundTasks[volume] == nil else { return }
        let generator = generator
        backgroundTasks[volume] = Task {
            let total = (try? await store.thumbnailBacklog(volume: volume)) ?? 0
            _ = try? await generator.runBackground(volume: volume) { report in
                Task { @MainActor in
                    guard !self.isIndexing else { return }
                    let done = report.previews + report.full
                    self.activity = "Making thumbnails: \(min(done, total * 2) * 100 / max(1, total * 2))%"
                    self.onContentChanged?()
                }
            }
            backgroundTasks[volume] = nil
            if !isIndexing { activity = "" }
            onContentChanged?()
            startSceneAnalysis()
        }
    }

    /// Similar scenes and near-duplicates, from stored thumbnails, for the whole library at once. One
    /// run at a time, and one more if thumbnails finished meanwhile.
    func setFindsSimilarScenes(_ finds: Bool) {
        findsSimilarScenes = finds
        if finds { startSceneAnalysis() }
    }

    private func startSceneAnalysis() {
        guard findsSimilarScenes else { return }
        guard sceneTask == nil else {
            analyzesAgain = true
            return
        }
        let scenes = scenes
        let store = store
        sceneTask = Task {
            repeat {
                analyzesAgain = false
                let total = (try? await store.sceneAnalysisBacklog(revision: SceneAnalyzer.revision)) ?? 0
                // A run that stopped after analyzing and before grouping groups at the next launch.
                let report = try? await Task.detached(priority: .utility) { [hasGroupedScenes] in
                    try await scenes.run(groupsAnyway: !hasGroupedScenes) { report in
                        Task { @MainActor in
                            guard !self.isIndexing, total > 0, self.backgroundTasks.isEmpty else { return }
                            self.activity = "Finding similar photos: \(min(100, report.analyzed * 100 / total))%"
                        }
                    }
                }.value
                if report?.grouping != nil { hasGroupedScenes = true }
                if !isIndexing, backgroundTasks.isEmpty, total > 0 { activity = "" }
                if let grouping = report?.grouping, grouping.added + grouping.removed > 0 { onContentChanged?() }
            } while analyzesAgain && findsSimilarScenes
            sceneTask = nil
        }
    }

    private static func describe(_ report: IndexReport) -> String {
        switch report.outcome {
        case .completed where report.scan.isRootDenied:
            return "macOS didn't allow Photon to read this folder."
        case .completed:
            let changed = report.scan.added + report.scan.modified + report.scan.removed
            return "Done. \(changed) changed, \(report.scan.unchanged) unchanged, \(report.processed) read."
        case .cancelled:
            return "Stopped."
        case .volumeOffline:
            return "The volume went offline. Indexing continues when it's back."
        case .volumeFailing:
            return "The volume isn't responding. Indexing continues when it's reconnected."
        }
    }
}

/// What Settings shows about space on the internal disk.
struct StorageReport: Sendable, Hashable {
    var usage: StorageUsage
    /// Every pack, bytes not yet freed included, as the cache limit counts it.
    var packBytes: Int64
    var databaseBytes: Int64
}

/// An opened library, on its way from a background task to the main thread.
public struct LibraryHandle: Sendable {
    let store: LibraryStore
}
