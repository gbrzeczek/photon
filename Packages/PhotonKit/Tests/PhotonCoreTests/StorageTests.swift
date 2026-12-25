import Foundation
import Testing

@testable import PhotonCore

/// What thumbnails take, removing them, and removing drives and folders from the library.
@Suite("Storage")
struct StorageTests {
    /// Stores one small and one large thumbnail for a file's asset, 10 and 100 bytes.
    private func store(_ files: [FileInstance], in library: TestLibrary) async throws {
        let small = try await library.store.insertThumbnailPack(tier: .small)
        let large = try await library.store.insertThumbnailPack(tier: .large)
        let records = files.enumerated().map { index, file in
            ThumbnailRecord(
                assetID: file.assetID, instanceID: file.id, size: file.size, modifiedTime: file.modifiedTime,
                state: .complete, dominantColor: 1,
                locations: [
                    ThumbnailLocation(tier: .small, packID: small, offset: Int64(index * 10), length: 10, width: 1, height: 1),
                    ThumbnailLocation(tier: .large, packID: large, offset: Int64(index * 100), length: 100, width: 1, height: 1),
                ])
        }
        #expect(try await library.store.recordThumbnails(records).count == files.count)
    }

    private func thumbnailCount(_ library: TestLibrary) async throws -> Int {
        try await library.count("SELECT count(*) FROM thumbnails")
    }

    @Test("Usage adds up by folder, and copies count at the folder holding them all")
    func usage() async throws {
        let library = try await TestLibrary()
        let other = try await library.store.insertVolume(uuid: "B", name: "B", capacity: nil, filesystem: nil).id
        try await library.store.addRoot(volume: library.volume, relativePath: "Media/Photos")
        try await library.store.addRoot(volume: other, relativePath: "")
        let a = try await library.addIndexed("a.jpg", directory: "Media/Photos/2020", hash: TestLibrary.hash(1))
        let b = try await library.addIndexed("b.jpg", directory: "Media/Photos/2021/May", hash: TestLibrary.hash(2))
        // In two folders of one drive, and on two drives.
        let c = try await library.addIndexed("c.jpg", directory: "Media/Photos/2020", hash: TestLibrary.hash(3))
        _ = try await library.addIndexed("c.jpg", directory: "Media/Photos/2021", hash: TestLibrary.hash(3))
        let d = try await library.addIndexed("d.jpg", directory: "Media/Photos/2020", hash: TestLibrary.hash(4))
        _ = try await library.addIndexed("d.jpg", directory: "", on: other, hash: TestLibrary.hash(4))
        try await store([a, b, c, d], in: library)

        let usage = try await library.store.storageUsage()
        let one = ThumbnailUsage(small: 10, large: 100)
        #expect(usage.total == ThumbnailUsage(small: 40, large: 400))
        #expect(usage.shared == one)
        #expect(usage.volumes.map(\.scope.volume) == [library.volume, other])
        let drive = usage.volumes[0]
        #expect(drive.usage == ThumbnailUsage(small: 30, large: 300) && !drive.isRoot)
        let photos = try #require(drive.children.first)
        #expect(photos.scope.path == "Media/Photos" && photos.isRoot && photos.usage == drive.usage)
        #expect(photos.children.map(\.scope.path) == ["Media/Photos/2020", "Media/Photos/2021"])
        #expect(photos.children.allSatisfy { $0.usage == one })
        #expect(usage.volumes[1].usage.total == 0 && usage.volumes[1].isRoot)

        // What a folder says it would free is what removing it frees, and nothing more.
        try await library.store.removeThumbnails(in: photos.children[0].scope, tiers: [.large])
        #expect(try await library.store.storageUsage().total == ThumbnailUsage(small: 40, large: 300))
        try await library.store.removeThumbnails(in: drive.scope, tiers: Set(ThumbnailTier.allCases))
        #expect(try await library.store.storageUsage().total == one)
        try await library.store.removeThumbnails(in: nil, tiers: Set(ThumbnailTier.allCases))
        #expect(try await library.store.storageUsage().total.total == 0)
    }

    @Test("Removing a drive takes its files, and a favorite on it comes back when it's added again")
    func removeDrive() async throws {
        let library = try await TestLibrary()
        let other = try await library.store.insertVolume(uuid: "B", name: "B", capacity: nil, filesystem: nil).id
        for volume in [library.volume, other] { try await library.store.addRoot(volume: volume, relativePath: "") }
        let plain = try await library.addIndexed("plain.jpg", hash: TestLibrary.hash(1))
        let favorite = try await library.addIndexed("favorite.jpg", hash: TestLibrary.hash(2))
        try await library.favorite(favorite.assetID)
        let shared = try await library.addIndexed("shared.jpg", hash: TestLibrary.hash(3))
        _ = try await library.addIndexed("shared.jpg", on: other, hash: TestLibrary.hash(3))
        let raw = try await library.addIndexed("pair.dng", hash: TestLibrary.hash(4))
        _ = try await library.addIndexed("pair.jpg", hash: TestLibrary.hash(5))
        #expect(try await library.store.pairStacks(volume: library.volume).added == 1)
        try await store([plain, favorite, shared, raw], in: library)
        let drive = BrowseScope(volume: library.volume, path: "")
        try await library.store.setFolder(drive, hidden: true)
        // A place in All Items is on a photo that's about to go.
        try await library.execute(
            "INSERT INTO sessions (library_source, sort_key, anchor_asset_id, current_asset_id, updated_at) VALUES (1, 'date', ?, ?, 0)",
            [plain.assetID.rawValue, plain.assetID.rawValue])

        let removal = try await library.store.removeFromLibrary(drive)
        #expect(removal.files == 5 && removal.removedVolume)
        #expect(try await library.store.allVolumes().map(\.id) == [other])
        #expect(try await library.store.hiddenFolders().isEmpty)
        #expect(try await library.store.assetCount() == 2)
        #expect(try await library.count("SELECT count(*) FROM stacks") == 0)
        #expect(try await library.count("SELECT count(*) FROM sessions WHERE anchor_asset_id IS NULL") == 1)
        // Only the photo still on the other drive keeps its thumbnails.
        #expect(try await thumbnailCount(library) == 2)
        #expect(try await library.count("PRAGMA foreign_key_check") == 0)

        let again = try await library.store.insertVolume(uuid: "VOLUME-A", name: "A", capacity: 1, filesystem: "exfat").id
        let back = try await library.addIndexed("favorite.jpg", on: again, hash: TestLibrary.hash(2))
        #expect(back.assetID == favorite.assetID)
        #expect(try await library.asset(back).isFavorite)
        #expect(try await library.store.thumbnailBacklog(volume: again) == 1)
    }

    @Test("Removing an added folder leaves the others on its drive, and the last one takes the drive")
    func removeFolder() async throws {
        let library = try await TestLibrary()
        for path in ["Photos", "Photos/Best", "Photos 2"] {
            try await library.store.addRoot(volume: library.volume, relativePath: path)
            try await library.add("a.jpg", directory: path)
        }
        try await library.add("b.jpg", directory: "Photos/Rest")
        func scope(_ path: String) -> BrowseScope { BrowseScope(volume: library.volume, path: path) }
        for path in ["Photos", "Photos/Best", "Photos/Rest"] { try await library.store.setFolder(scope(path), expanded: true) }

        await #expect(throws: LibraryError.notFound) { try await library.store.removeFromLibrary(scope("Photos/Rest")) }
        let removal = try await library.store.removeFromLibrary(scope("Photos"))
        #expect(removal.files == 2 && !removal.removedVolume)
        #expect(try await library.store.roots(volume: library.volume).map(\.relativePath) == ["Photos 2", "Photos/Best"])
        #expect(try await library.store.knownDirectories(volume: library.volume, under: "").sorted() == ["Photos 2", "Photos/Best"])
        #expect(try await library.store.expandedFolders() == [scope("Photos/Best")])

        _ = try await library.store.removeFromLibrary(scope("Photos/Best"))
        #expect(try await library.store.removeFromLibrary(scope("Photos 2")).removedVolume)
        #expect(try await library.store.allVolumes().isEmpty)
        #expect(try await library.store.assetCount() == 0)
    }

    @Test("A folder inside another added folder goes without its files, which the other still covers")
    func removeNestedFolder() async throws {
        let library = try await TestLibrary()
        for path in ["", "Photos"] { try await library.store.addRoot(volume: library.volume, relativePath: path) }
        try await library.add("a.jpg", directory: "Photos")
        let removal = try await library.store.removeFromLibrary(BrowseScope(volume: library.volume, path: "Photos"))
        #expect(removal == LibraryRemoval())
        #expect(try await library.store.assetCount() == 1)
        #expect(try await library.store.roots(volume: library.volume).map(\.relativePath) == [""])
    }

    @Test("The database shrinks once most of it is unused")
    func reclaim() async throws {
        let library = try await TestLibrary()
        try await library.store.addRoot(volume: library.volume, relativePath: "")
        _ = try await library.store.applyDirectory(
            volume: library.volume, directory: "Folder", files: (0..<30_000).map { TestLibrary.file("IMG_\($0).jpg") })
        _ = try await library.store.removeFromLibrary(BrowseScope(volume: library.volume, path: ""))
        let before = await library.store.databaseByteCount()
        try await library.store.reclaimDatabaseSpace()
        #expect(await library.store.databaseByteCount() * 4 < before)
        #expect(try await library.store.allVolumes().isEmpty)
    }
}
