import Foundation
import Testing

@testable import PhotonCore

/// Hidden folders, and what the library records after a rename or a move to the Trash.
@Suite("Hidden folders and file records")
struct FileRecordTests {
    private func names(_ library: TestLibrary, _ source: BrowseSource, showsHidden: Bool = false) async throws -> Set<String> {
        let result = try await library.store.browse(
            source, sort: .default, options: BrowseOptions(showsHidden: showsHidden))
        let rows = try await library.store.browseRows(instances: result.instanceIDs)
        return Set(rows.map(\.path.string))
    }

    @Test("A hidden folder and everything below it leave every source, and come back when shown")
    func hiddenFolders() async throws {
        let library = try await TestLibrary()
        try await library.add("a.jpg", directory: "Photos")
        try await library.add("b.jpg", directory: "Photos/Private")
        try await library.add("c.jpg", directory: "Photos/Private/Deeper")
        // A sibling whose name starts the same isn't inside it.
        try await library.add("d.jpg", directory: "Photos/Private Ish")
        let favorite = try await library.add("e.jpg", directory: "Photos/Private")
        try await library.favorite(favorite.assetID)

        let photos = BrowseScope(volume: library.volume, path: "Photos")
        try await library.store.setFolder(BrowseScope(volume: library.volume, path: "Photos/Private"), hidden: true)

        let shown: Set = ["Photos/a.jpg", "Photos/Private Ish/d.jpg"]
        #expect(try await names(library, .folder(photos)) == shown)
        #expect(try await names(library, .allItems) == shown)
        #expect(try await names(library, .favorites).isEmpty)
        #expect(try await names(library, .allItems, showsHidden: true).count == 5)

        try await library.store.setFolder(BrowseScope(volume: library.volume, path: "Photos/Private"), hidden: false)
        #expect(try await names(library, .allItems).count == 5)
        #expect(try await library.store.hiddenFolders().isEmpty)
    }

    @Test("A hidden drive takes all its files out of every source, and they come back when shown")
    func hiddenDrive() async throws {
        let library = try await TestLibrary()
        try await library.add("a.jpg", directory: "")
        try await library.add("b.jpg", directory: "Photos")
        let drive = BrowseScope(volume: library.volume, path: "")
        try await library.store.setFolder(drive, hidden: true)
        #expect(try await names(library, .allItems).isEmpty)
        #expect(try await names(library, .allItems, showsHidden: true).count == 2)
        try await library.store.setFolder(drive, hidden: false)
        #expect(try await names(library, .allItems).count == 2)
    }

    @Test("A rename keeps the file's asset, and with it everything attached")
    func renameKeepsAsset() async throws {
        let library = try await TestLibrary()
        let file = try await library.addIndexed("IMG_1.jpg", hash: TestLibrary.hash(1))
        try await library.favorite(file.assetID)
        try await library.store.recordRename(file.id, to: "Beach.jpg")

        let renamed = try #require(try await library.store.fileInstances([file.id]).first)
        #expect(renamed.path.name == "Beach.jpg")
        #expect(renamed.assetID == file.assetID)
        #expect(try await library.store.asset(file.assetID)?.isFavorite == true)
    }

    @Test("A rescan that already listed the new name loses its duplicate row, not the original")
    func renameAfterRescan() async throws {
        let library = try await TestLibrary()
        let file = try await library.addIndexed("IMG_1.jpg", hash: TestLibrary.hash(1))
        let listed = try await library.add("Beach.jpg")
        try await library.store.recordRename(file.id, to: "Beach.jpg")

        #expect(try await library.store.fileInstances([listed.id]).isEmpty)
        #expect(try await library.store.fileInstances([file.id]).first?.path.name == "Beach.jpg")
        #expect(try await library.count("SELECT COUNT(*) FROM file_instances") == 1)
        #expect(try await library.count("SELECT COUNT(*) FROM assets") == 1)
    }

    @Test("A trashed file's asset survives only if something refers to it, so a put-back file finds it again")
    func removal() async throws {
        let library = try await TestLibrary()
        let kept = try await library.addIndexed("kept.jpg", hash: TestLibrary.hash(1))
        let plain = try await library.addIndexed("plain.jpg", hash: TestLibrary.hash(2))
        try await library.favorite(kept.assetID)
        try await library.store.recordRemoval([kept.id, plain.id])

        #expect(try await library.count("SELECT COUNT(*) FROM file_instances") == 0)
        #expect(try await library.store.asset(kept.assetID)?.isFavorite == true)
        #expect(try await library.store.asset(plain.assetID) == nil)

        // Put back from the Trash: listed again, hashed, and merged into the favorite.
        let back = try await library.addIndexed("kept.jpg", hash: TestLibrary.hash(1))
        #expect(back.assetID == kept.assetID)
    }

    @Test("A Live Photo's still finds its movie, and each file of a pair finds the others")
    func pairs() async throws {
        let library = try await TestLibrary()
        let still = try await library.add("IMG_7.HEIC")
        let movie = try await library.add("IMG_7.MOV")
        let raw = try await library.add("IMG_8.dng")
        let jpeg = try await library.add("IMG_8.jpg")
        let alone = try await library.add("IMG_9.jpg")
        try await library.execute(
            "UPDATE assets SET kind = 2, duration_seconds = 3 WHERE id = ?", [movie.assetID.rawValue])
        try await library.store.pairStacks(volume: library.volume)

        #expect(try await library.store.livePhotoMotion(of: still.id)?.id == movie.id)
        #expect(try await library.store.livePhotoMotion(of: movie.id) == nil)
        #expect(try await library.store.livePhotoMotion(of: jpeg.id) == nil)
        #expect(try await library.store.pairCompanions(of: still.id).map(\.id) == [movie.id])
        #expect(try await library.store.pairCompanions(of: raw.id).map(\.id) == [jpeg.id])
        #expect(try await library.store.pairCompanions(of: alone.id).isEmpty)
    }
}
