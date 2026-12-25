import AppKit
import Foundation
import PhotonCore
import PhotonMedia
import Testing

@testable import PhotonUI

/// The library is queried again every couple of seconds while it's indexed and thumbnails are made.
/// None of that may show, apart from what's new.
@Suite("Reloading in place", .serialized)
@MainActor
struct ReloadTests {
    private func withBrowser(_ body: (BrowserFixture) async throws -> Void) async throws {
        let fixture = try await BrowserFixture(count: 2000)
        defer { fixture.tearDown() }
        try await body(fixture)
    }

    /// Newer than everything in the fixture, so they go above it all.
    private func addNewerFiles(_ count: Int, to browser: BrowserFixture) async throws {
        let store = browser.library.store
        let volume = browser.scope.volume
        let files = (0..<count).map { index in
            ScannedFile(
                name: "NEW_\(index).JPG", kind: .photo, size: Int64(9000 + index),
                modifiedTime: FileTimestamp(nanoseconds: Int64(1_000_000 + index) * 1_000_000_000))
        }
        _ = try await store.applyDirectory(volume: volume, directory: "Root/New", files: files)
        let indexed = try await store.instances(volume: volume, directory: "Root/New").enumerated().map { index, instance in
            IndexedFile(
                instanceID: instance.id, size: instance.size, modifiedTime: instance.modifiedTime,
                hash: try #require(ContentHash(bytes: Data(repeating: UInt8(200 + index), count: 32))),
                metadata: MediaMetadata(pixelWidth: 1500, pixelHeight: 1000))
        }
        _ = try await store.applyIndexed(indexed)
    }

    private func shownTiles(_ browser: BrowserFixture) -> [Int64: TileLayer] {
        let layers = browser.grid.host.layer?.sublayers?.first?.sublayers ?? []
        let tiles = layers.compactMap { $0 as? TileLayer }.filter { !$0.isHidden }
        return Dictionary(tiles.map { ($0.assetID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func jpeg() throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test("Tiles on screen keep their layers and pictures when new photos arrive above them")
    func tilesStay() async throws {
        try await withBrowser { browser in
            browser.grid.scroll(toTop: 900)
            browser.flushFrame()
            let cache = browser.library.loader.cache
            let thumbnail = try #require(DecodedThumbnail.decodeForTesting(jpeg()))
            let assets = shownTiles(browser).keys.map(AssetID.init(rawValue:))
            for asset in assets { cache.insert(thumbnail, asset: asset) }
            await browser.waitForResult { browser.model.reload(keepPosition: true) }
            let before = shownTiles(browser)
            #expect(before.values.allSatisfy { $0.picture != nil })
            // Memory may let go of a picture that's still on screen.
            for asset in assets { cache.remove(asset: asset) }

            try await addNewerFiles(3, to: browser)
            await browser.waitForResult { browser.model.reload(keepPosition: true) }
            #expect(browser.model.itemCount == 2003)
            let after = shownTiles(browser)
            let kept = before.keys.filter { after[$0] != nil }
            #expect(kept.count > before.count / 2)
            #expect(kept.allSatisfy { after[$0] === before[$0] && after[$0]?.picture != nil })
            // Each is where its new row belongs, and those that left the screen are hidden.
            #expect(after.count == browser.grid.visibleTileCount)
            #expect(after.values.allSatisfy { browser.model.result.assetIDs[$0.row] == $0.assetID })
        }
    }

    @Test("A reload that moves the content to keep its place doesn't bring up the jump buttons")
    func jumpButtonsStayHidden() async throws {
        try await withBrowser { browser in
            browser.grid.scroll(toTop: 900)
            browser.container.jumps.hideAll()
            try await addNewerFiles(40, to: browser)
            await browser.waitForResult { browser.model.reload(keepPosition: true) }
            #expect(browser.grid.scrollTopForMeasuring > 900)
            #expect(!browser.container.jumps.isJumpVisibleForTesting)
        }
    }

    @Test("The list's rows keep their text while their pages are read again")
    func listRowsStay() async throws {
        try await withBrowser { browser in
            browser.model.setViewMode(.list)
            let pages = browser.model.pages
            for _ in 0..<500 where pages.row(0) == nil { try await Task.sleep(for: .milliseconds(10)) }
            let row = try #require(pages.row(0))
            // The second comes before the first one's page has been read.
            browser.model.pages.reset(browser.model.result)
            #expect(pages.row(0) == row)
            browser.model.pages.reset(browser.model.result)
            #expect(pages.row(0) == row)
        }
    }
}
