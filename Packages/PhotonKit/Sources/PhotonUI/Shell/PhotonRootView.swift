import AppKit
import PhotonCore
import PhotonIndex
import SwiftUI

extension FocusedValues {
    @Entry public var browserModel: BrowserModel?
}

/// The app's window: folders in the sidebar, and the grid or list beside them.
public struct PhotonRootView: View {
    @State private var state: LoadState = .loading
    @State private var quitObserver: (any NSObjectProtocol)?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    private let launch: LaunchSettings

    private enum LoadState {
        case loading
        case failed(String)
        case ready(BrowserLibrary, BrowserModel)
    }

    public init() { launch = LaunchSettings() }

    public var body: some View {
        Group {
            switch state {
            case .loading:
                Color.clear
            case .failed(let message):
                ContentUnavailableView(
                    "Can't Open the Library", systemImage: "exclamationmark.triangle", description: Text(message))
            case .ready(let library, let model):
                BrowserShell(library: library, model: model)
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .task { await load() }
        .task { openDevelopmentWindow() }
    }

    /// `PHOTON_OPEN_WINDOW`, for looking at the other windows the way `PHOTON_SNAPSHOT` looks at this one.
    private func openDevelopmentWindow() {
        switch ProcessInfo.processInfo.environment["PHOTON_OPEN_WINDOW"] {
        case "settings": openSettings()
        case "storage":
            SettingsPane.initial = .storage
            openSettings()
        case let id? where id == PhotonWindowID.keyboardShortcuts || id == PhotonWindowID.acknowledgements:
            openWindow(id: id)
        default: break
        }
    }

    private func load() async {
        guard case .loading = state else { return }
        DevelopmentHooks.applyAppearance()
        let url = launch.libraryURL
        do {
            let handle = try await Task.detached(priority: .userInitiated) { try BrowserLibrary.open(url: url) }.value
            let settings = AppSettings.shared
            let library = BrowserLibrary(
                handle, ejectScope: launch.ejectScope, thumbnailCacheByteLimit: settings.thumbnailCacheByteLimit,
                findsSimilarScenes: settings.stacksSimilarPhotos)
            let model = BrowserModel(library: library, settings: settings)
            settings.browser = model
            if let layout = launch.layoutMode { model.setLayoutMode(layout) }
            // The last session comes first: it's what launch is measured by, and it needs no volumes.
            let restored = await model.restoreLastSession(
                opensViewer: launch.restoresViewer && settings.reopensViewer)
            state = .ready(library, model)
            quitObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak model] _ in
                MainActor.assumeIsolated {
                    model?.saveSessionBeforeQuit()
                    library.pasteboard.applicationWillQuit()
                }
            }
            await library.start()
            if restored {
                model.leaveVanishedFolder()
            } else {
                model.openFirstFolder()
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// What a launch can override. Tests and measurements use these to stay away from the real library.
struct LaunchSettings {
    var libraryURL: URL?
    /// Nil keeps what Settings says.
    var layoutMode: TileLayoutMode?
    /// Disk images only, unless nothing about this launch says it's a test or a measurement. Whoever
    /// sets `PHOTON_LIBRARY` is running the app for a reason of their own, and a real drive mustn't be
    /// within its reach.
    var ejectScope = EjectScope.diskImagesOnly
    /// Tests and measurements start from the grid, whatever the last run ended on.
    var restoresViewer = true

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        libraryURL = environment["PHOTON_LIBRARY"].map { URL(fileURLWithPath: $0) }
        switch environment["PHOTON_LAYOUT"] {
        case "aspect": layoutMode = .aspect
        case "square": layoutMode = .square
        default:
            // Measurements compare like with like, whatever the last development run chose.
            if environment["PHOTON_PERF_OUT"] != nil { layoutMode = .square }
        }
        if environment["PHOTON_NO_VIEWER_RESTORE"] != nil || environment["PHOTON_PERF_OUT"] != nil {
            restoresViewer = false
        }
        if !AppSettings.isDevelopmentLaunch(environment: environment) {
            ejectScope = .anyExternalVolume
        }
    }
}

/// Reads nothing that indexing changes, such as the folders or volumes. Each change would rebuild the
/// toolbar, which shows as a flicker.
private struct BrowserShell: View {
    let library: BrowserLibrary
    let model: BrowserModel
    @State private var isChoosingFolder = false

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(library: library, model: model) { model.smartAlbumRequest = SmartAlbumRequest(album: $0) }
                .navigationSplitViewColumnWidth(min: 180, ideal: 240)
        } detail: {
            detail
                .inspector(isPresented: Binding(get: { model.isInspectorShown }, set: { model.isInspectorShown = $0 })) {
                    InspectorView(library: library, model: model)
                        .inspectorColumnWidth(min: 240, ideal: 280, max: 400)
                }
        }
        .focusedSceneValue(\.browserModel, model)
        .toolbar { toolbar }
        .modifier(SearchField(model: model))
        .modifier(WindowTitle(library: library, model: model))
        .sheet(item: Binding(get: { model.smartAlbumRequest }, set: { model.smartAlbumRequest = $0 })) { request in
            SmartAlbumEditor(library: library, model: model, album: request.album)
        }
    }

    @ViewBuilder
    private var detail: some View {
        ZStack {
            BrowserContentRepresentable(model: model)
            EmptyLibraryWelcome(library: library, addFolder: chooseFolder)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar(library: library, model: model) }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { BackButton(model: model) }
        ToolbarItemGroup {
            SizeControl(model: model)
            Picker(
                "View",
                selection: Binding(get: { model.viewMode }, set: { model.setViewMode($0) })
            ) {
                Label("Tiles", systemImage: "square.grid.2x2").tag(BrowserViewMode.tiles)
                Label("List", systemImage: "list.bullet").tag(BrowserViewMode.list)
            }
            .pickerStyle(.segmented)
            .help("Show as tiles or a list")

            Menu("Sort", systemImage: "arrow.up.arrow.down") { SortMenuItems(model: model) }
                .help("Sort order")

            KindFilterMenu(model: model)

            AddFolderButton(library: library, action: chooseFolder)
        }
        ToolbarItem { FavoriteButton(model: model) }
        ToolbarItem { InspectorButton(model: model) }
        ToolbarItem { FullScreenButton() }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        if panel.runModal() == .OK, let url = panel.url {
            library.addFolder(url)
        }
    }
}

/// The welcome, while the library has no folders. Its own view, because the folders change all through
/// indexing.
private struct EmptyLibraryWelcome: View {
    let library: BrowserLibrary
    let addFolder: () -> Void

    var body: some View {
        if library.hasLoadedFolders, library.folders.isEmpty, !library.isIndexing {
            WelcomeView(addFolder: addFolder) { library.addFolder($0) }
        }
    }
}

/// Its own view, so that indexing starting or ending doesn't rebuild the toolbar.
private struct AddFolderButton: View {
    let library: BrowserLibrary
    let action: () -> Void

    var body: some View {
        Button("Add Folder…", systemImage: "folder.badge.plus", action: action)
            .disabled(library.isIndexing)
            .help("Add a folder to the library")
    }
}

/// Its own view, like `SizeControl`, because these values change often. Reading them in `BrowserShell`
/// would rebuild the toolbar for every step of a pinch and every change of selection.
private struct StatusBar: View {
    let library: BrowserLibrary
    let model: BrowserModel

    var body: some View {
        HStack {
            VolumeBadge(model: model)
            // On the count alone. On the bar, SwiftUI would give every text in it the same identifier,
            // and a notice beside the count would make two.
            Text(status)
                .accessibilityIdentifier("photon.status")
            Spacer()
            if let message = model.notice ?? library.lastError ?? library.volumeNotice
                ?? (library.activity.isEmpty ? nil : library.activity)
            {
                Text(message).lineLimit(1)
            } else if let denied = deniedVolumeName {
                AccessNotice(volumeName: denied)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }

    /// An online volume macOS wouldn't let Photon read, preferring the one showing.
    private var deniedVolumeName: String? {
        let denied = library.deniedVolumes.intersection(library.onlineVolumes)
        guard let volume = model.scope.map(\.volume).flatMap({ denied.contains($0) ? $0 : nil }) ?? denied.first
        else { return nil }
        return library.name(of: volume)
    }

    private var status: String {
        if model.isViewerOpen, !model.viewerStatus.isEmpty { return model.viewerStatus }
        let items = model.itemCount.formatted()
        let noun = switch model.kindFilter {
        case .photo?: model.itemCount == 1 ? "photo" : "photos"
        case .video?: model.itemCount == 1 ? "video" : "videos"
        case nil: model.itemCount == 1 ? "item" : "items"
        }
        let count = model.selectedCount > 0
            ? "\(model.selectedCount.formatted()) of \(items) selected" : "\(items) \(noun)"
        switch model.kindFilter {
        case .photo?: return count + " · Photos only"
        case .video?: return count + " · Videos only"
        case nil: return count
        }
    }
}

/// macOS refused to let Photon list a drive, so its photos stay on stored thumbnails until the user allows
/// it. Only System Settings can change that, so the notice takes them there.
struct AccessNotice: View {
    let volumeName: String

    /// Privacy & Security, at Files & Folders, where Removable Volumes is listed for each app.
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!

    var body: some View {
        HStack(spacing: 6) {
            Label("Photon isn't allowed to read “\(volumeName)”", systemImage: "hand.raised")
                .lineLimit(1)
            Button("Open Privacy Settings…") { NSWorkspace.shared.open(Self.settingsURL) }
                .buttonStyle(.link)
                .help("Allow Photon under Files & Folders, then reconnect the drive")
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("photon.access")
    }
}

/// Says when the folder showing can't do everything. A disconnected drive is a normal state, so this is
/// quiet: everything but the original files keeps working.
private struct VolumeBadge: View {
    let model: BrowserModel

    var body: some View {
        if model.scope != nil {
            switch model.scopeAccess {
            case .offline:
                Label("\(model.volumeName ?? "Volume") is offline", systemImage: "externaldrive.badge.xmark")
                    .help("Browsing from stored thumbnails. Connect the drive to see the originals.")
            case .readOnly:
                Label("Read Only", systemImage: "lock")
                    .help("This volume can't be changed, so Rename and Move to Trash aren't available.")
            case .writable:
                EmptyView()
            }
        }
    }
}

/// Up a folder, or back out of the viewer. Its own view, so that opening the viewer doesn't rebuild the
/// toolbar during the transition.
private struct BackButton: View {
    let model: BrowserModel

    var body: some View {
        if model.isViewerOpen {
            Button("Back", systemImage: "chevron.backward") { model.closeViewer() }
                .help("Go back to the browser")
        } else {
            Button("Enclosing Folder", systemImage: "chevron.up") { model.openParent() }
                .disabled(!model.canOpenParent)
                .help("Go to the enclosing folder")
        }
    }
}

/// Tile size in the browser, and zoom in the viewer. Its own view, so that neither rebuilds the toolbar.
private struct SizeControl: View {
    let model: BrowserModel

    var body: some View {
        if model.isViewerOpen {
            ControlGroup {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { model.stepZoom(larger: false) }
                    .help("Zoom out")
                Button("Zoom In", systemImage: "plus.magnifyingglass") { model.stepZoom(larger: true) }
                    .help("Zoom in")
            }
            .disabled(model.viewerCaption?.isVideo == true)
        } else if model.viewMode == .tiles {
            Slider(
                value: Binding(get: { model.tileSize }, set: { model.setTileSizeFromSlider($0) }),
                in: Double(TileMetrics.minimumTile)...Double(TileMetrics.maximumTile)
            )
            .frame(width: 120)
            .accessibilityLabel("Tile size")
            .help("Tile size")
        }
    }
}

/// Enters or leaves full screen, the same as Ctrl-Cmd-F and the window's green button. Its own view,
/// so that the window's state doesn't rebuild the toolbar.
private struct FullScreenButton: View {
    @State private var window: NSWindow?
    @State private var isFullScreen = false

    var body: some View {
        Button(
            isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
            systemImage: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        ) {
            window?.toggleFullScreen(nil)
        }
        .help(isFullScreen ? "Exit full screen" : "Enter full screen")
        .background(WindowReader(window: $window))
        .onChange(of: window) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            refresh()
        }
    }

    /// Read from the window itself, rather than from which notification came, so it can't drift.
    private func refresh() { isFullScreen = window?.styleMask.contains(.fullScreen) == true }
}

/// The window a view is in. In full screen, the toolbar moves into a window of its own, which can't
/// become main, so only a window that can is reported: that's the one full screen applies to.
private struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView { Probe { [binding = $window] in binding.wrappedValue = $0 } }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Probe: NSView {
        private let found: (NSWindow?) -> Void

        init(found: @escaping (NSWindow?) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used.") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.canBecomeMain else { return }
            // Not during the view update that moved it.
            DispatchQueue.main.async { [found] in found(window) }
        }
    }
}

/// Favorite or unfavorite what the commands act on. Its own view, because its state follows the selection.
/// Filled while the inspector is showing. Its own view, so the toolbar doesn't rebuild when it changes.
private struct InspectorButton: View {
    let model: BrowserModel

    var body: some View {
        let isShown = model.isInspectorShown
        Button("Inspector", systemImage: isShown ? "info.circle.fill" : "info.circle") { model.toggleInspector() }
            .help(isShown ? "Hide the inspector" : "Show the inspector")
            .accessibilityIdentifier("photon.inspectorButton")
            .accessibilityValue(isShown ? "Shown" : "Hidden")
    }
}

private struct FavoriteButton: View {
    let model: BrowserModel

    var body: some View {
        let isFavorite = model.actionStateToken >= 0 && model.actionItemsAreFavorites
        Button(isFavorite ? "Unfavorite" : "Favorite", systemImage: isFavorite ? "heart.fill" : "heart") {
            model.toggleFavorite()
        }
        .disabled(!model.hasActionItems)
        .help(isFavorite ? "Remove from Favorites" : "Add to Favorites")
    }
}

/// The search field in the toolbar. A modifier with its own text, so that typing doesn't run
/// `BrowserShell`'s body, and it filters after a short pause.
private struct SearchField: ViewModifier {
    let model: BrowserModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .searchable(text: $text, placement: .toolbar, prompt: "Search")
            .searchFocused($isFocused)
            .task(id: text) {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                model.setSearch(text)
            }
            .onChange(of: model.source) { text = "" }
            .onChange(of: model.searchFocusRequest) { isFocused = true }
    }
}

/// The folder in the browser, and the photo's name and date in the viewer, as Preview shows a file's.
/// A modifier, so that a new photo or a volume's counts changing doesn't run `BrowserShell`'s body.
private struct WindowTitle: ViewModifier {
    let library: BrowserLibrary
    let model: BrowserModel

    func body(content: Content) -> some View {
        content
            .navigationTitle(model.viewerCaption?.name ?? title)
            .navigationSubtitle(model.viewerCaption?.detail ?? "")
    }

    private var title: String {
        switch model.source {
        case nil: return "Photon"
        case .allItems: return "All Items"
        case .favorites: return "Favorites"
        case .album(let id): return library.albums.first { $0.id == id }?.name ?? "Album"
        case .tag(let id): return library.tags.first { $0.id == id }?.name ?? "Tag"
        case .folder(let scope):
            return scope.path.split(separator: "/").last.map(String.init)
                ?? library.volumes.first { $0.volume.id == scope.volume }?.volume.name ?? "Photon"
        }
    }
}

/// Show all, photos only or videos only. Its own view, so a change doesn't rebuild the toolbar. The
/// symbol fills while a filter is on, as Mail's does.
private struct KindFilterMenu: View {
    let model: BrowserModel

    var body: some View {
        let isOn = model.kindFilter != nil
        Menu("Show", systemImage: isOn ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") {
            KindFilterItems(model: model)
        }
        .help(isOn ? "Showing \(model.kindFilter == .photo ? "photos" : "videos") only" : "Show only photos or videos")
        .accessibilityIdentifier("photon.kindFilter")
    }
}

/// The filter's choices, for the toolbar and the View menu.
struct KindFilterItems: View {
    let model: BrowserModel

    var body: some View {
        Picker(
            "Show",
            selection: Binding(get: { model.kindFilter }, set: { model.setKindFilter($0) })
        ) {
            Text("Photos and Videos").tag(MediaKind?.none)
            Text("Photos Only").tag(MediaKind?.some(.photo))
            Text("Videos Only").tag(MediaKind?.some(.video))
        }
        .pickerStyle(.inline)
    }
}

struct SortMenuItems: View {
    let model: BrowserModel

    var body: some View {
        ForEach(SortKey.allCases, id: \.self) { key in
            Toggle(
                title(key),
                isOn: Binding(get: { model.sort.key == key }, set: { _ in model.chooseSort(key) }))
        }
        Divider()
        Picker(
            "Order",
            selection: Binding(
                get: { model.sort.ascending },
                set: { model.setSort(BrowseSort(key: model.sort.key, ascending: $0)) })
        ) {
            Text("Ascending").tag(true)
            Text("Descending").tag(false)
        }
        .pickerStyle(.inline)
    }

    private func title(_ key: SortKey) -> String {
        switch key {
        case .date: "Date"
        case .name: "Name"
        case .size: "Size"
        case .type: "Kind"
        case .duration: "Duration"
        }
    }
}

/// The app's menus, with their shortcuts. Each one acts on the focused window's browser.
public struct PhotonCommands: Commands {
    @FocusedValue(\.browserModel) private var model
    private let updater: (any AppUpdater)?

    /// - Parameter updater: Nil in a build that can't update, which leaves its command out.
    public init(updater: (any AppUpdater)? = nil) {
        self.updater = updater
    }

    private var isViewing: Bool { model?.isViewerOpen == true }

    private var ejectTitle: String {
        guard model?.canEjectVolume == true, let name = model?.volumeName else { return "Eject" }
        return "Eject “\(name)”"
    }

    public var body: some Commands {
        HelpCommands(updater: updater)
        CommandGroup(after: .newItem) {
            Button("New Album…") {
                if let name = NamePrompt.ask("New Album", message: "", initial: "Untitled Album", action: "Create") {
                    model?.newAlbum(named: name, addingItems: false)
                }
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(model == nil)
            Button("New Smart Album…") { model?.smartAlbumRequest = SmartAlbumRequest(album: nil) }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(model == nil)
            Divider()
            Button("Rename…") { model?.renameActionItem() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model?.canRename != true)
            Button("Move to Trash") {
                // A menu takes Command-Delete before a text field does, so the search field gets it back.
                if NSApp.keyWindow?.firstResponder is NSText {
                    NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else {
                    model?.moveActionItemsToTrash()
                }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(model?.canMoveToTrash != true)
            Divider()
            Button(ejectTitle) { model?.ejectVolume() }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(model?.canEjectVolume != true)
        }
        CommandGroup(before: .toolbar) {
            Button("as Tiles") { model?.setViewMode(.tiles) }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(model == nil)
            Button("as List") { model?.setViewMode(.list) }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(model == nil)
            Divider()
            Button(isViewing ? "Zoom In" : "Increase Tile Size") { model?.stepZoom(larger: true) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(!isViewing && model?.viewMode != .tiles)
            Button(isViewing ? "Zoom Out" : "Decrease Tile Size") { model?.stepZoom(larger: false) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!isViewing && model?.viewMode != .tiles)
            Button("Zoom to Fit") { model?.zoomViewerToFit() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!isViewing)
            Toggle(
                "Keep Aspect Ratio",
                isOn: Binding(
                    get: { model?.layoutMode == .aspect },
                    set: { model?.setLayoutMode($0 ? .aspect : .square) })
            )
            .disabled(model == nil)
            Divider()
            Button("Open in Viewer") { model?.openViewer() }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(model?.canOpenViewer != true)
            Button("Close Viewer") { model?.closeViewer() }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(!isViewing)
            Divider()
            if let model {
                Menu("Sort By") { SortMenuItems(model: model) }
                Menu("Show") { KindFilterItems(model: model) }
            }
            Toggle(
                "Expand Stacks",
                isOn: Binding(get: { model?.expandsStacks == true }, set: { model?.setExpandsStacks($0) })
            )
            .disabled(model == nil)
            Toggle(
                "Show Hidden Folders",
                isOn: Binding(
                    get: { model?.showsHiddenFolders == true }, set: { model?.setShowsHiddenFolders($0) })
            )
            .keyboardShortcut(".", modifiers: [.command, .shift])
            .disabled(model == nil)
            // Their keys are the grid's and the list's, so the search field keeps Command-arrows. The
            // current row isn't observed, so Open Stack stays enabled and does nothing off a stack.
            Button("Open Stack    ⌘→") { model?.openStack() }
                .disabled(model == nil)
            Button("Close Stack    ⌘←") { model?.closeStack() }
                .disabled(model?.canCloseStack != true)
            Button(model?.isInspectorShown == true ? "Hide Inspector" : "Show Inspector") { model?.toggleInspector() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(model == nil)
            Button("Enclosing Folder") { model?.openParent() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(model?.canOpenParent != true)
            Divider()
        }
        CommandGroup(after: .pasteboard) {
            Button("Select None") { model?.selectNone() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(model == nil)
            Divider()
            Button("Find") { model?.focusSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model == nil)
        }
        CommandMenu("Image") {
            if let model { ImageMenuItems(model: model) }
        }
        CommandMenu("Video") {
            if let model { VideoMenuItems(model: model) }
        }
        SidebarCommands()
    }
}

/// The Video menu, for the video in the viewer. Its keys are the viewer's, not the menu's: Space, M,
/// the brackets and Shift-arrows would be taken from the search field if they were menu shortcuts, so
/// the titles name them instead.
private struct VideoMenuItems: View {
    let model: BrowserModel

    var body: some View {
        let state = model.videoMenu
        Button(state.isPlaying ? "Pause    Space" : "Play    Space") { model.togglePlayback() }
            .disabled(!state.isReady)
        Button("Skip Back 5 Seconds    ⇧←") { model.skipVideo(forward: false) }
            .disabled(!state.isReady)
        Button("Skip Forward 5 Seconds    ⇧→") { model.skipVideo(forward: true) }
            .disabled(!state.isReady)
        Divider()
        Button(state.isMuted ? "Unmute    M" : "Mute    M") { model.toggleVideoMute() }
            .disabled(!state.isReady)
        Divider()
        Button("Slower    [") { model.stepVideoSpeed(faster: false) }
            .disabled(!state.isReady || state.speed <= 0.25)
        Button("Faster    ]") { model.stepVideoSpeed(faster: true) }
            .disabled(!state.isReady || state.speed >= 2)
        Button("Normal Speed    =") { model.resetVideoSpeed() }
            .disabled(!state.isReady || state.speed == 1)
    }
}

/// The Image menu: favorites, albums and tags for what the commands act on.
private struct ImageMenuItems: View {
    let model: BrowserModel

    var body: some View {
        let hasItems = model.actionStateToken >= 0 && model.hasActionItems
        // Period and Delete aren't bound here: a menu takes a key before a text field does, so typing a
        // period or deleting in the search field would change the library. Grid, list and viewer handle
        // them, and the context menu shows them.
        Button(model.actionItemsAreFavorites ? "Unfavorite" : "Favorite") { model.toggleFavorite() }
            .disabled(!hasItems)
        Divider()
        // Command shortcuts never reach a text field as typing, so these can be the menu's.
        Button("Rotate Right") { model.rotate(clockwise: true) }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!hasItems || !model.canRotateActionItems)
        Button("Rotate Left") { model.rotate(clockwise: false) }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(!hasItems || !model.canRotateActionItems)
        Divider()
        Menu("Add to Album") {
            ForEach(model.library.albums.filter { !$0.isSmart }) { album in
                Button(album.name) { model.addToAlbum(album.id) }
            }
            Divider()
            Button("New Album…") {
                if let name = NamePrompt.ask(
                    "New Album", message: "Add the selected items to a new album.", initial: "Untitled Album",
                    action: "Create")
                {
                    model.newAlbum(named: name, addingItems: true)
                }
            }
        }
        .disabled(!hasItems)
        if let album = model.currentManualAlbum {
            Button("Remove from “\(album.name)”") { model.removeFromAlbum() }
                .disabled(!hasItems)
        }
        Button("Add Tag…") {
            if let name = NamePrompt.ask("Add Tag", message: "Tag the selected items.", initial: "", action: "Add") {
                model.addTag(named: name)
            }
        }
        .disabled(!hasItems)
    }
}
