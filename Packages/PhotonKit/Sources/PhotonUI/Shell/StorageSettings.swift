import AppKit
import PhotonCore
import SwiftUI

/// Settings → Storage: what Photon keeps on this Mac, by drive and folder, and ways to remove it.
struct StorageSettings: View {
    @Bindable var settings: AppSettings
    @State private var report: StorageReport?
    @State private var expanded: Set<BrowseScope>
    @State private var isWorking = false

    /// - Parameter expanded: Drives and folders open at first, for rendering them.
    init(settings: AppSettings, expanded: Set<BrowseScope> = []) {
        self.settings = settings
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        Form {
            thumbnails
            drives
            library
        }
        .formStyle(.grouped)
        .task(id: settings.browser == nil) { await measure() }
    }

    // MARK: Sections

    private var thumbnails: some View {
        Section {
            Picker(
                "Thumbnail cache limit",
                selection: Binding(
                    get: { settings.thumbnailCacheLimit },
                    set: { limit in
                        settings.thumbnailCacheLimit = limit
                        let bytes = settings.thumbnailCacheByteLimit
                        run { await $0.library.setThumbnailCacheByteLimit(bytes) }
                    })
            ) {
                ForEach(AppSettings.cacheLimitChoices, id: \.self) { Text("\($0) GB").tag($0) }
            }
            LabeledContent {
                HStack {
                    if isWorking { ProgressView().controlSize(.small) }
                    Text(report.map { Self.size($0.packBytes) } ?? "—")
                        .monospacedDigit()
                        .accessibilityIdentifier("photon.settings.cacheUsed")
                    actions(for: nil, usage: report?.usage.total ?? ThumbnailUsage(), name: "All Drives")
                }
            } label: {
                Text("In use")
                if let total = report?.usage.total, total.total > 0 {
                    Text("\(Self.size(total.small)) small, \(Self.size(total.large)) large")
                }
            }
        } header: {
            Text("Thumbnails")
        } footer: {
            footer(
                "When the cache is full, large thumbnails are removed, least recently used first and favorites last. Small ones stay, so every photo shows something while its drive is disconnected."
            )
        }
    }

    @ViewBuilder
    private var drives: some View {
        if let report, let library = settings.browser?.library, !report.usage.volumes.isEmpty {
            Section {
                ForEach(StorageRow.visible(report.usage.volumes, expanded: expanded)) { row in
                    switch row.content {
                    case .folder(let folder): folderRow(folder, depth: row.depth, library: library)
                    case .more(let count, let bytes):
                        LabeledContent("\(count) smaller folders") { Text(Self.size(bytes)).monospacedDigit() }
                            .foregroundStyle(.secondary)
                            .padding(.leading, Self.indent(row.depth))
                    }
                }
                if report.usage.shared.total > 0 {
                    LabeledContent {
                        Text(Self.size(report.usage.shared.total)).monospacedDigit()
                    } label: {
                        Text("On more than one drive")
                        Text("Kept until removed for all drives")
                    }
                }
            } header: {
                Text("Thumbnails by Drive")
            } footer: {
                footer(
                    "Removed thumbnails are made again as you browse, while the drive is connected. A photo in several folders counts in the folder that holds them all."
                )
            }
        }
    }

    private var library: some View {
        Section {
            LabeledContent {
                HStack {
                    Text(report.map { Self.size($0.databaseBytes) } ?? "—").monospacedDigit()
                    Button("Show in Finder") {
                        guard let url = settings.browser?.library.store.databaseURL else { return }
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .disabled(settings.browser == nil)
                }
            } label: {
                Text("Library")
            }
        } footer: {
            footer(
                "The library and its thumbnails are on this Mac. Photon never writes its own files to your drives, and only reads your photos and videos."
            )
        }
    }

    private func footer(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }

    // MARK: Rows

    private func folderRow(_ folder: FolderUsage, depth: Int, library: BrowserLibrary) -> some View {
        let isDrive = folder.scope.path.isEmpty
        let isOnline = library.onlineVolumes.contains(folder.scope.volume)
        let name = library.name(of: folder.scope)
        let isExpanded = expanded.contains(folder.scope)
        return LabeledContent {
            HStack {
                Text(Self.size(folder.usage.total)).monospacedDigit()
                actions(for: folder, usage: folder.usage, name: name)
            }
        } label: {
            HStack(spacing: 6) {
                Button {
                    if isExpanded { expanded.remove(folder.scope) } else { expanded.insert(folder.scope) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(folder.children.isEmpty ? 0 : 1)
                .disabled(folder.children.isEmpty)
                .accessibilityHidden(folder.children.isEmpty)
                .accessibilityLabel(isExpanded ? "Collapse \(name)" : "Expand \(name)")
                Image(systemName: isDrive ? (isOnline ? "externaldrive" : "externaldrive.badge.xmark") : "folder")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).lineLimit(1).truncationMode(.middle)
                    if isDrive, !isOnline {
                        Text("Not connected").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.leading, Self.indent(depth))
        }
        .help(folder.scope.path.isEmpty ? name : "\(library.name(of: folder.scope.volume))/\(folder.scope.path)")
    }

    /// - Parameter folder: Nil for the whole library.
    private func actions(for folder: FolderUsage?, usage: ThumbnailUsage, name: String) -> some View {
        Menu {
            Button("Remove Large Thumbnails…") {
                removeThumbnails(folder, usage: usage, name: name, tiers: [.large])
            }
            .disabled(usage.large == 0)
            Button("Remove All Thumbnails…") {
                removeThumbnails(folder, usage: usage, name: name, tiers: Set(ThumbnailTier.allCases))
            }
            .disabled(usage.total == 0)
            if let folder, folder.isRoot || folder.scope.path.isEmpty {
                Divider()
                Button("Remove \(folder.scope.path.isEmpty ? "Drive" : "Folder") from Library…", role: .destructive) {
                    run { model in
                        // Its space is freed behind it, and this is where to see that.
                        if await model.confirmRemoveFromLibrary(folder.scope) { await model.library.reclaimSpace() }
                    }
                }
                .disabled(settings.browser?.library.isIndexing != false)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isWorking || settings.browser == nil)
        .accessibilityLabel("Actions for \(name)")
    }

    // MARK: Actions

    private func removeThumbnails(
        _ folder: FolderUsage?, usage: ThumbnailUsage, name: String, tiers: Set<ThumbnailTier>
    ) {
        let isAll = tiers.contains(.small)
        let bytes = Self.size(isAll ? usage.total : usage.large)
        var detail = "This frees \(bytes) on this Mac. No photo or video is changed. "
        detail += isAll
            ? "Until thumbnails are made again, photos show as plain colors."
            : "Small thumbnails stay, so photos look softer in large tiles."
        detail += " They're made again as you browse, while the drive is connected."
        if let library = settings.browser?.library, let volume = folder?.scope.volume,
            !library.onlineVolumes.contains(volume)
        {
            detail += " “\(library.name(of: volume))” isn't connected now."
        }
        let title = "Remove \(isAll ? "all" : "large") thumbnails for \(folder == nil ? "all drives" : "“\(name)”")?"
        guard NamePrompt.confirm(title, message: detail, action: "Remove") else { return }
        run { await $0.library.removeThumbnails(in: folder?.scope, tiers: tiers) }
    }

    /// One at a time, with the sizes read again afterwards.
    private func run(_ action: @escaping (BrowserModel) async -> Void) {
        guard let model = settings.browser, !isWorking else { return }
        isWorking = true
        Task {
            await action(model)
            await measure()
            isWorking = false
        }
    }

    private func measure() async {
        guard let library = settings.browser?.library, let measured = await library.storageReport() else { return }
        report = measured
    }

    private static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
    private static func indent(_ depth: Int) -> CGFloat { CGFloat(depth) * 16 }
}

/// One line of the tree of drives and folders. Only open folders have lines for what's in them.
struct StorageRow: Identifiable, Hashable {
    enum Content: Hashable {
        case folder(FolderUsage)
        case more(count: Int, bytes: Int64)
    }

    /// A folder can hold thousands of others, and the ones worth cleaning up are the largest.
    static let folderLimit = 50

    var id: String
    var depth: Int
    var content: Content

    static func visible(_ folders: [FolderUsage], expanded: Set<BrowseScope>) -> [StorageRow] {
        var rows: [StorageRow] = []
        func add(_ folder: FolderUsage, depth: Int) {
            let id = "\(folder.scope.volume.rawValue)/\(folder.scope.path)"
            rows.append(StorageRow(id: id, depth: depth, content: .folder(folder)))
            guard expanded.contains(folder.scope) else { return }
            for child in folder.children.prefix(folderLimit) { add(child, depth: depth + 1) }
            let rest = folder.children.dropFirst(folderLimit)
            if !rest.isEmpty {
                let bytes = rest.reduce(0) { $0 + $1.usage.total }
                rows.append(
                    StorageRow(id: id + "//more", depth: depth + 1, content: .more(count: rest.count, bytes: bytes)))
            }
        }
        for folder in folders { add(folder, depth: 0) }
        return rows
    }
}
