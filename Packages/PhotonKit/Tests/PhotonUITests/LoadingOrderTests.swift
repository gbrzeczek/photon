import AppKit
import Foundation
import PhotonCore
import Testing

@testable import PhotonUI

/// Tiles keep their places while files are being read, and sort once at the end.
@Suite("Order while loading", .serialized)
@MainActor
struct LoadingOrderTests {
    /// Adds a file newer than every other, which the default sort puts first. Returns its asset.
    private func addNewest(_ browser: BrowserFixture) async throws -> Int64 {
        let store = browser.library.store
        let volume = browser.scope.volume
        let files = try await store.instances(volume: volume, directory: "Root/Sub").map {
            ScannedFile(name: $0.path.name, kind: .photo, size: $0.size, modifiedTime: $0.modifiedTime)
        }
        let newest = ScannedFile(
            name: "NEW_\(files.count).JPG", kind: .photo, size: 5,
            modifiedTime: FileTimestamp(nanoseconds: Int64(files.count) * 1_000_000_000))
        _ = try await store.applyDirectory(volume: volume, directory: "Root/Sub", files: files + [newest])
        let instance = try await store.instance(
            volume: volume, path: RelativePath(directory: "Root/Sub", name: newest.name))
        return try #require(instance).assetID.rawValue
    }

    @Test("New photos go last while loading, and the sort lands at the end with the view still at the top", arguments: [false, true])
    func holdsThenSorts(aspectLayout: Bool) async throws {
        let browser = try await BrowserFixture(aspectLayout: aspectLayout)
        defer { browser.tearDown() }
        let before = browser.model.result.assetIDs
        browser.library.setIndexingForTesting(true)
        let added = try await addNewest(browser)

        await browser.waitForResult { browser.library.onContentChanged?() }
        #expect(browser.model.result.assetIDs == before + [added])
        #expect(browser.model.isOrderHeld)
        #expect(browser.grid.isAtTop)

        await browser.waitForResult { browser.library.setIndexingForTesting(false) }
        #expect(browser.model.result.assetIDs == [added] + before)
        #expect(!browser.model.isOrderHeld)
        #expect(browser.grid.isAtTop)
    }

    @Test("A view scrolled down keeps its tile in place when the sort lands")
    func sortKeepsPlace() async throws {
        let browser = try await BrowserFixture()
        defer { browser.tearDown() }
        browser.library.setIndexingForTesting(true)
        _ = try await addNewest(browser)
        await browser.waitForResult { browser.library.onContentChanged?() }
        browser.grid.scroll(to: ViewAnchor(row: 150, screenY: 300))
        let before = try #require(browser.grid.captureAnchor())
        let asset = browser.model.result.assetIDs[before.row]

        await browser.waitForResult { browser.library.setIndexingForTesting(false) }
        let row = try #require(browser.model.result.row(of: AssetID(rawValue: asset)))
        #expect(row == before.row + 1)
        #expect(abs(browser.grid.tileLayout.frame(of: row).midY - browser.grid.scrollTopForMeasuring - before.screenY) < 1)
    }

    @Test("Choosing a sort while loading sorts at once, even if more files land before it does")
    func chosenSortApplies() async throws {
        let browser = try await BrowserFixture()
        defer { browser.tearDown() }
        browser.library.setIndexingForTesting(true)
        let added = try await addNewest(browser)
        await browser.waitForResult {
            browser.model.setSort(BrowseSort(key: .date, ascending: true))
            browser.model.reload(keepPosition: true, holdsOrder: true)
        }
        #expect(browser.model.result.assetIDs.last == added)
        #expect(browser.model.result.assetIDs == browser.model.result.assetIDs.sorted())
        #expect(!browser.model.isOrderHeld)
    }
}
