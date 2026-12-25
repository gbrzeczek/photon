import AppKit
import Foundation
import PhotonCore
import SwiftUI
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
        // Saved behind the change, in order, so the last write is what the store keeps.
        await library.folderWritesForTesting?.value
        #expect(try await library.store.expandedFolders() == [sub])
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

    @Test("Hiding a library root leaves for All Items, and the browser doesn't open it again by itself")
    func hideRoot() async throws {
        let browser = try await BrowserFixture(count: 10)
        defer { browser.tearDown() }
        let model = browser.model
        #expect(model.itemCount == 10)

        model.setFolder(browser.scope, hidden: true)
        try await waitUntil { model.source == .allItems && model.itemCount == 0 && !model.isLoading }
        await browser.waitForResult { model.open(.favorites) }
        await browser.waitForResult { model.openFirstFolder() }
        #expect(model.source == .allItems)

        model.setFolder(browser.scope, hidden: false)
        try await waitUntil { model.itemCount == 10 }
        await browser.waitForResult { model.openFirstFolder() }
        #expect(model.scope == browser.scope)
    }

    @Test("A disconnected root and the folders in it can be hidden, and the root removed, from the sidebar's context menu")
    func offlineMenus() async throws {
        let browser = try await BrowserFixture(count: 1)
        defer { browser.tearDown() }
        #expect(browser.library.onlineVolumes.isEmpty)
        browser.library.setFolder(browser.scope, expanded: true)
        let view = NSHostingView(
            rootView: LibrarySidebar(library: browser.library, model: browser.model) { _ in }
                .frame(width: 240, height: 500))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        // The root and the folder in it are the last two rows, and the only ones with this menu.
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            guard let outline = outline(in: view) else { return false }
            return (0..<outline.numberOfRows).suffix(2).map { menuTitles(outline, row: $0, window: window) }
                == [["Hide Folder", "", "Remove Folder from Library…"], ["Hide Folder"]]
        }
    }

    private func outline(in view: NSView) -> NSOutlineView? {
        (view as? NSOutlineView) ?? view.subviews.lazy.compactMap { outline(in: $0) }.first
    }

    /// What a right click on a row offers.
    private func menuTitles(_ outline: NSOutlineView, row: Int, window: NSWindow) -> [String] {
        let point = outline.convert(CGPoint(x: 100, y: outline.rect(ofRow: row).midY), to: nil)
        let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        guard let menu = outline.menu(for: event) else { return [] }
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu.items.map(\.title)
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

    @Test("Only the latest open lands, and opening a source on its way does nothing more")
    func openRace() async throws {
        let browser = try await BrowserFixture(count: 10)
        defer { browser.tearDown() }
        let model = browser.model
        browser.model.select(row: 3)

        // Indexing asks for the same folder with every report, before the first open has landed.
        model.open(.favorites)
        model.open(.favorites)
        #expect(model.openingSource == .favorites)
        // A later click wins over an earlier one, whichever lookup finishes first.
        await browser.waitForResult {
            model.open(.allItems)
            #expect(model.openingSource == .allItems)
        }
        #expect(model.source == .allItems)
        #expect(model.openingSource == nil)

        // Nothing still on its way can reset what happens next.
        model.select(row: 3)
        model.openViewer()
        await browser.open(browser.scope)
        await browser.waitForResult { model.open(.allItems) }
        model.select(row: 3)
        #expect(model.openingSource == nil && model.source == .allItems && model.selection.currentRow == 3)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}
