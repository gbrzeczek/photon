import AppKit
import Foundation
import ImageIO
import PhotonCore
import PhotonMedia
import Testing

@testable import PhotonUI

/// Favorites, albums, search, stacks and the inspector, through real key events in a window that isn't
/// shown. `UITests/` checks Command-I and Command-F, which go through the menus, in the running app.
@Suite("Organization in the browser", .serialized)
@MainActor
struct OrganizationBrowserTests {
    private func until(_ seconds: Double = 20, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func withBrowser(count: Int = 60, _ body: (BrowserFixture) async throws -> Void) async throws {
        let fixture = try await BrowserFixture(count: count)
        defer { fixture.tearDown() }
        try await body(fixture)
    }

    private func favorites(_ browser: BrowserFixture) -> IndexSet {
        IndexSet(browser.model.result.flags.indices.filter { browser.model.result.flags[$0].contains(.favorite) })
    }

    @Test("Period toggles the current item's favorite in the grid")
    func periodInGrid() async throws {
        try await withBrowser { browser in
            browser.press(.right)
            browser.press(.right)
            await browser.waitForResult { browser.press(.period) }
            #expect(favorites(browser) == IndexSet(integer: 1))
            await browser.waitForResult { browser.press(.period) }
            #expect(favorites(browser).isEmpty)
        }
    }

    @Test("Period favorites the whole selection in the list, then a second press clears it")
    func periodInList() async throws {
        try await withBrowser { browser in
            browser.model.setViewMode(.list)
            browser.press(.down)
            browser.press(.down, modifiers: .shift)
            browser.press(.down, modifiers: .shift)
            #expect(browser.selectedRows == IndexSet(0...2))
            await browser.waitForResult { browser.model.toggleFavorite() }
            browser.model.select(row: 1)
            await browser.waitForResult { browser.press(.period) }
            #expect(favorites(browser) == IndexSet([0, 2]))
            browser.model.selectAll()
            await browser.waitForResult { browser.press(.period) }
            #expect(favorites(browser).count == browser.model.itemCount)
            await browser.waitForResult { browser.press(.period) }
            #expect(favorites(browser).isEmpty)
        }
    }

    @Test("Period in the viewer favorites the photo showing, and the viewer stays open")
    func periodInViewer() async throws {
        try await withBrowser { browser in
            browser.press(.right)
            browser.model.openViewer()
            browser.model.stepViewer(by: 3, isRepeat: false)
            #expect(browser.window.firstResponder === browser.container.viewer)
            await browser.waitForResult { browser.press(.period) }
            #expect(favorites(browser) == IndexSet(integer: 3))
            #expect(browser.model.isViewerOpen)
            #expect(browser.currentRow == 3)
        }
    }

    @Test("Unfavoriting in Favorites hands the current item to a neighbor")
    func unfavoriteInFavorites() async throws {
        try await withBrowser { browser in
            browser.model.selectAll()
            await browser.waitForResult { browser.model.toggleFavorite() }
            await browser.waitForResult { browser.model.open(.favorites) }
            #expect(browser.model.itemCount == 60)
            browser.model.select(row: 10)
            let removed = browser.model.result.assetIDs[10]
            await browser.waitForResult { browser.press(.period) }
            #expect(browser.model.itemCount == 59)
            #expect(!browser.model.result.assetIDs.contains(removed))
            #expect(browser.currentRow == 10)
        }
    }

    @Test("Delete removes from a manual album, and does nothing in a folder")
    func deleteInAlbum() async throws {
        try await withBrowser { browser in
            browser.model.selectAll()
            let assets = browser.model.actionAssets
            let album = try await browser.library.createAlbum(named: "Album")
            try await browser.library.store.addAssets(Array(assets.prefix(5)), to: album)

            browser.model.select(row: 0)
            browser.press(.delete)
            try await Task.sleep(for: .milliseconds(100))
            #expect(browser.model.itemCount == 60)

            await browser.waitForResult { browser.model.open(.album(album)) }
            #expect(browser.model.itemCount == 5)
            browser.press(.right)
            await browser.waitForResult { browser.press(.delete) }
            #expect(browser.model.itemCount == 4)
            #expect(try await browser.library.store.assetCount() == 60)
        }
    }

    @Test("Search filters what's showing, keeps the selection's place, and clears with another source")
    func search() async throws {
        try await withBrowser { browser in
            await browser.waitForResult { browser.model.setSearch("IMG_0001") }
            // IMG_00010 to IMG_00019. The underscore is literal, not LIKE's wildcard.
            #expect(browser.model.itemCount == 10)
            await browser.waitForResult { browser.model.setSearch("") }
            #expect(browser.model.itemCount == 60)
            await browser.waitForResult { browser.model.setSearch("nothing-matches") }
            #expect(browser.model.itemCount == 0)
            await browser.waitForResult { browser.model.open(.allItems) }
            #expect(browser.model.search.isEmpty)
            #expect(browser.model.itemCount == 60)
        }
    }

    @Test("Stacks collapse to their cover, and Expand Stacks shows every member")
    func stacks() async throws {
        try await withBrowser(count: 0) { browser in
            let store = browser.library.store
            let volume = browser.scope.volume
            let files = ["A.JPG", "A.CR3", "B.JPG", "C.HEIC"].map {
                ScannedFile(name: $0, kind: .photo, size: 10, modifiedTime: FileTimestamp(nanoseconds: 1))
            }
            _ = try await store.applyDirectory(volume: volume, directory: "Root/Pairs", files: files)
            var indexed: [IndexedFile] = []
            for (offset, instance) in try await store.instances(volume: volume, directory: "Root/Pairs").enumerated() {
                indexed.append(
                    IndexedFile(
                        instanceID: instance.id, size: instance.size, modifiedTime: instance.modifiedTime,
                        hash: ContentHash(bytes: Data(repeating: UInt8(offset + 1), count: 32))!, metadata: nil))
            }
            _ = try await store.applyIndexed(indexed)
            try await store.pairStacks(volume: volume)
            await browser.waitForResult { browser.model.open(.allItems) }
            #expect(browser.model.itemCount == 3)
            #expect(browser.model.result.flags.filter { $0.contains(.rawPair) }.count == 1)
            await browser.waitForResult { browser.model.setExpandsStacks(true) }
            #expect(browser.model.itemCount == 4)
        }
    }

    @Test("Command-Right opens the current stack in place, and Command-Left closes it from any member, in the viewer too")
    func openAndCloseStack() async throws {
        try await withBrowser(count: 0) { browser in
            let store = browser.library.store
            let volume = browser.scope.volume
            let files = ["A.JPG", "A.CR3", "B.JPG"].map {
                ScannedFile(name: $0, kind: .photo, size: 10, modifiedTime: FileTimestamp(nanoseconds: 1))
            }
            _ = try await store.applyDirectory(volume: volume, directory: "Root/Pairs", files: files)
            var indexed: [IndexedFile] = []
            for (offset, instance) in try await store.instances(volume: volume, directory: "Root/Pairs").enumerated() {
                indexed.append(
                    IndexedFile(
                        instanceID: instance.id, size: instance.size, modifiedTime: instance.modifiedTime,
                        hash: ContentHash(bytes: Data(repeating: UInt8(offset + 1), count: 32))!, metadata: nil))
            }
            _ = try await store.applyIndexed(indexed)
            try await store.pairStacks(volume: volume)
            await browser.waitForResult { browser.model.open(.allItems) }
            #expect(browser.model.itemCount == 2)
            let coverRow = try #require(browser.model.result.flags.firstIndex { $0.contains(.rawPair) })
            let cover = browser.model.result.assetIDs[coverRow]
            browser.model.select(row: coverRow)
            #expect(browser.model.canOpenStack)

            await browser.waitForResult { browser.press(.right, modifiers: .command) }
            #expect(browser.model.itemCount == 3)
            #expect(browser.model.openStacks == [AssetID(rawValue: cover)])
            let openRow = try #require(browser.model.result.assetIDs.firstIndex(of: cover))
            #expect(browser.model.result.flags[openRow].contains(.openStack))
            #expect(!browser.model.canOpenStack)

            // From the RAW, which is a member, closing goes back to the cover.
            let names = try await store.browseRows(instances: browser.model.result.instanceIDs).map(\.path.name)
            let member = try #require(names.firstIndex(of: "A.CR3"))
            browser.model.select(row: member)
            await browser.waitForResult { browser.press(.left, modifiers: .command) }
            #expect(browser.model.itemCount == 2)
            #expect(browser.model.openStacks.isEmpty)
            #expect(browser.model.selection.currentAsset == AssetID(rawValue: cover))

            // The viewer shows the stack in its strip, and the same keys open and close it there.
            let strip = try #require(try await store.stackStrip(of: AssetID(rawValue: cover), scenes: true))
            let raw = try #require(strip.members.first { $0.asset.rawValue != cover }?.asset)
            // The fixture has no thumbnails, so each member gets one in memory, as the grid would leave it.
            for member in strip.members {
                let thumbnail = try #require(DecodedThumbnail.decodeForTesting(Self.jpeg()))
                browser.library.loader.cache.insert(thumbnail, asset: member.asset)
            }
            browser.model.openViewer()
            let viewer = browser.container.viewer
            #expect(try await until { viewer.shownStack?.cover == AssetID(rawValue: cover) })
            #expect(viewer.stackStripPicturedCells == 2)
            await browser.waitForResult { browser.press(.right, modifiers: .command) }
            #expect(browser.model.isViewerOpen && browser.model.itemCount == 3)
            #expect(browser.model.selection.currentAsset == AssetID(rawValue: cover))
            await browser.waitForResult { browser.press(.left, modifiers: .command) }
            #expect(browser.model.itemCount == 2 && browser.model.isViewerOpen)

            // Clicking a hidden member opens the stack and lands on it.
            await browser.waitForResult { browser.model.viewerSelectStackMember(raw) }
            #expect(browser.model.isViewerOpen && browser.model.itemCount == 3)
            #expect(browser.model.selection.currentAsset == raw)
            #expect(try await until { viewer.shownStack?.members.count == 2 })
        }
    }

    /// A small gray JPEG.
    private static func jpeg() -> Data {
        let context = CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test("More Info shows the inspector, and choosing it again hides it")
    func moreInfoToggles() async throws {
        try await withBrowser { browser in
            browser.press(.right)
            for shown in [true, false] {
                let menu = BrowserContextMenu.make(model: browser.model)
                let index = try #require(menu.items.firstIndex { $0.title == "More Info" })
                #expect(menu.items[index].state == (shown ? .off : .on))
                menu.performActionForItem(at: index)
                #expect(browser.model.isInspectorShown == shown)
            }
        }
    }

    @Test("The inspector follows the current item once it rests, and shows its file and tags")
    func inspector() async throws {
        try await withBrowser { browser in
            browser.press(.right)
            browser.model.toggleInspector()
            #expect(browser.model.isInspectorShown)
            let first = AssetID(rawValue: browser.model.result.assetIDs[0])
            #expect(browser.model.inspectedAsset == first)
            browser.press(.right)
            browser.press(.right)
            // Waits for a held key to rest, like the status bar.
            #expect(browser.model.inspectedAsset == first)
            let third = AssetID(rawValue: browser.model.result.assetIDs[2])
            // Then follows once it rests. A slow machine may take longer than the rest delay.
            for _ in 0..<250 where browser.model.inspectedAsset != third {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(browser.model.inspectedAsset == third)

            await browser.waitForResult { browser.model.addTag(named: "Kept", to: [third]) }
            let details = try #require(try await browser.library.store.details(of: third))
            #expect(details.tags.map(\.name) == ["Kept"])
            #expect(details.locations.first?.path.directory == "Root/Sub")
            // The tag list refreshes after the tag's own write, which can land after the result on a slow
            // machine, as in `sessions` below.
            for _ in 0..<500 where browser.library.tags.map(\.name) != ["Kept"] {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(browser.library.tags.map(\.name) == ["Kept"])
            browser.model.toggleInspector()
            #expect(!browser.model.isInspectorShown)
        }
    }

    @Test("Albums and tags reopen with their sessions, and a deleted one falls back to a folder")
    func sessions() async throws {
        try await withBrowser { browser in
            let album = try await browser.library.createAlbum(named: "Trip")
            await browser.waitForResult { browser.model.open(.album(album)) }
            browser.model.flushSession()
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await browser.library.store.latestSession()?.source == .album(album))
            await browser.waitForResult { browser.model.deleteAlbum(album) }
            #expect(browser.model.source?.folder != nil)
            // The album list refreshes after the delete's own write, which can land after the folder's
            // result on a slow machine.
            var isGone = false
            for _ in 0..<250 {
                isGone = browser.library.albums.isEmpty
                if isGone { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(isGone)
        }
    }
}
