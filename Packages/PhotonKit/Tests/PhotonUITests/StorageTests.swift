import AppKit
import Foundation
import PhotonCore
import PhotonIndex
import PhotonMedia
import PhotonTestSupport
import Testing

@testable import PhotonUI

/// Settings' Storage pane, and removing a drive or folder from the library while the browser shows it.
@Suite("Storage and removal", .serialized)
@MainActor
struct StorageTests {
    private func until(_ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test("A disconnected folder showing in the browser is removed, and the browser goes to what's left")
    func removeOffline() async throws {
        let browser = try await BrowserFixture(count: 10)
        defer { browser.tearDown() }
        #expect(browser.library.onlineVolumes.isEmpty)
        #expect(browser.model.itemCount == 10)
        #expect(await browser.model.removeFromLibrary(browser.scope))
        #expect(browser.library.folders.isEmpty && browser.library.volumes.isEmpty)
        #expect(!browser.library.isIndexing)
        #expect(try await until { browser.model.source == .allItems && browser.model.itemCount == 0 })
    }

    @Test("A connected folder is removed for good, its files stay as they were, and adding it brings back a favorite")
    func removeOnline() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "photon-remove-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let media = directory.appending(path: "media")
        var options = SyntheticLibrary.Options()
        options.fileCount = 12
        options.duplicateInterval = 0
        options.videoInterval = 0
        try await SyntheticLibrary(options: options).generateOffThePool(at: media)
        let names = try FileManager.default.subpathsOfDirectory(atPath: media.path).sorted()
        let url = directory.appending(path: "library/Library.sqlite")
        let handle = try await Task.detached { try BrowserLibrary.open(url: url) }.value
        let library = BrowserLibrary(handle)
        defer { library.loader.stop() }
        await library.start()

        library.addFolder(media)
        #expect(try await until { !library.isIndexing && library.onlineVolumes.count == 1 })
        let volume = try #require(library.onlineVolumes.first)
        #expect(try await until { try await library.store.thumbnailBacklog(volume: volume) == 0 })
        let root = try #require(library.folders.first { $0.isRoot })
        let scope = BrowseScope(volume: root.volume, path: root.path)
        let items = try await library.store.browse(.allItems, sort: .default)
        #expect(items.count == 12)
        let favorite = AssetID(rawValue: items.assetIDs[0])
        try await library.store.setFavorite([favorite], true)
        #expect(try #require(await library.storageReport()).usage.volumes.first?.usage.total ?? 0 > 0)

        #expect(await library.removeFromLibrary(scope))
        #expect(library.folders.isEmpty && library.onlineVolumes.isEmpty)
        #expect(library.indexer.scheduler(for: volume) == nil)
        await library.reclaimSpace()
        let report = try #require(await library.storageReport())
        #expect(report.packBytes == 0 && report.usage.volumes.isEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: media.path).sorted() == names)
        // A mount event doesn't bring it back.
        #expect(try await library.indexer.connectKnownVolumes().connections.isEmpty)

        library.addFolder(media)
        #expect(try await until { !library.isIndexing && library.onlineVolumes.count == 1 })
        #expect(library.lastError == nil)
        #expect(try await library.store.browse(.allItems, sort: .default).count == 12)
        #expect(try await library.store.browse(.favorites, sort: .default).assetIDs == [favorite.rawValue])
    }

    @Test("The tree of folders shows only open ones, and the smallest of many share a line")
    func rows() {
        let volume = VolumeID(rawValue: 1)
        func folder(_ path: String, _ children: [FolderUsage] = []) -> FolderUsage {
            FolderUsage(
                scope: BrowseScope(volume: volume, path: path), isRoot: path.isEmpty, usage: ThumbnailUsage(small: 5),
                children: children)
        }
        let drive = folder("", (0..<StorageRow.folderLimit + 3).map { folder("F\($0)") })
        #expect(StorageRow.visible([drive], expanded: []).count == 1)
        let rows = StorageRow.visible([drive], expanded: [drive.scope])
        #expect(rows.count == StorageRow.folderLimit + 2)
        #expect(rows.last?.content == .more(count: 3, bytes: 15))
        #expect(Set(rows.map(\.id)).count == rows.count)
    }
}
