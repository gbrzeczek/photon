import Foundation
import PhotonCore
import Testing

@testable import PhotonUI

/// Which folders are open in the sidebar's tree, kept in the library.
@Suite("Sidebar tree", .serialized)
@MainActor
struct SidebarTreeTests {
    @Test("Opening a folder opens the folders above it, and the tree is saved in the library")
    func revealAndSave() async throws {
        let browser = try await BrowserFixture(count: 10)
        defer { browser.tearDown() }
        let library = browser.library
        let root = browser.scope
        let sub = BrowseScope(volume: root.volume, path: root.path + "/Sub")

        library.revealInTree(sub)
        #expect(library.expandedFolders == [root])
        library.revealInTree(root)
        #expect(library.expandedFolders == [root])

        library.setFolder(sub, expanded: true)
        library.setFolder(root, expanded: false)
        #expect(library.expandedFolders == [sub])
        // Saved behind the change, so it's in the store once the write lands.
        var saved: Set<BrowseScope> = []
        for _ in 0..<100 {
            saved = try await library.store.expandedFolders()
            if saved == [sub] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(saved == [sub])
    }

    @Test("Hiding the folder showing goes up to one that shows, and its photos leave every source")
    func hideFolder() async throws {
        let browser = try await BrowserFixture(count: 10)
        defer { browser.tearDown() }
        let model = browser.model
        let sub = BrowseScope(volume: browser.scope.volume, path: browser.scope.path + "/Sub")
        await browser.open(sub)
        #expect(model.itemCount == 10)

        model.setFolder(sub, hidden: true)
        try await waitUntil { model.scope == browser.scope && model.itemCount == 0 && !model.isLoading }
        #expect(browser.library.isHidden(sub))

        model.setShowsHiddenFolders(true)
        try await waitUntil { model.itemCount == 10 }
        model.setShowsHiddenFolders(false)
        try await waitUntil { model.itemCount == 0 }

        model.setFolder(sub, hidden: false)
        try await waitUntil { model.itemCount == 10 }
        #expect(try await browser.library.store.hiddenFolders().isEmpty)
    }

    @Test("Photos only and videos only filter what's showing, and come back to both")
    func kindFilter() async throws {
        let browser = try await BrowserFixture(count: 10)
        defer { browser.tearDown() }
        let model = browser.model
        #expect(model.itemCount == 10)
        model.setKindFilter(.video)
        try await waitUntil { model.itemCount == 0 }
        model.setKindFilter(.photo)
        try await waitUntil { model.itemCount == 10 }
        model.setKindFilter(nil)
        try await waitUntil { model.itemCount == 10 && model.kindFilter == nil }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}
