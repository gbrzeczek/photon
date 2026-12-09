import Foundation
import PhotonCore
import PhotonIndex
import PhotonTestSupport
import Testing

@testable import PhotonMedia

@Suite("Finding similar scenes with Vision")
struct SceneAnalyzerTests {
    @Test("A resized copy stacks with its original, from thumbnails alone, while the drive is gone")
    func nearDuplicateFromThumbnails() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "photon-scenes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let media = directory.appending(path: "media", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let store = try LibraryStore(url: directory.appending(path: "library/Library.sqlite"))
        let indexer = LibraryIndexer(store: store, extractor: MediaMetadataReader())
        let packs = ThumbnailPackStore(store: store)
        let generator = ThumbnailGenerator(store: store, packs: packs, scheduler: { indexer.scheduler(for: $0) })

        // Drawn landscapes, never real photos. The copy is half the size, with the same capture date.
        let moment = "2024:05:01 10:00:00"
        try #require(SyntheticScenes.scene(width: 1600, height: 1200, seed: 42, captureDate: moment))
            .write(to: media.appending(path: "original.jpg"))
        try #require(SyntheticScenes.scene(width: 800, height: 600, seed: 42, captureDate: moment))
            .write(to: media.appending(path: "copy.jpg"))
        try #require(SyntheticScenes.scene(width: 1600, height: 1200, seed: 99, captureDate: "2024:05:02 10:00:00"))
            .write(to: media.appending(path: "other.jpg"))
        let volume = try #require(try await indexer.index(path: media.path).volumeID)
        _ = try await generator.runBackground(volume: volume)

        // Nothing below may read an original.
        try FileManager.default.removeItem(at: media)

        let analyzer = SceneAnalyzer(store: store, packs: packs)
        let report = try await analyzer.run()
        #expect(report.analyzed == 3 && report.failed == 0)
        #expect(report.grouping?.stacks == 1)
        #expect(try await analyzer.run().analyzed == 0)

        let result = try await store.browse(.allItems, sort: BrowseSort(key: .name, ascending: true))
        let names = try await store.browseRows(instances: result.instanceIDs).map(\.path.name)
        #expect(names == ["original.jpg", "other.jpg"])
        #expect(result.flags[0].contains(.nearDuplicates))
    }
}
