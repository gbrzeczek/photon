import Foundation
import PhotonCore
import PhotonTestSupport
import Testing

@testable import PhotonIndex

/// Rename and Move to Trash on a folder on the internal disk. The Trash here is a folder of the test's
/// own, so nothing lands in the user's.
@Suite("File operations")
struct FileOperationsTests {
    private final class Fixture: Sendable {
        let folder: TemporaryFolder
        let storeFolder: TemporaryFolder
        let trashFolder: TemporaryFolder
        let store: LibraryStore
        let indexer: LibraryIndexer
        let operations: FileOperations

        init() throws {
            folder = try TemporaryFolder()
            storeFolder = try TemporaryFolder()
            trashFolder = try TemporaryFolder()
            store = try LibraryStore(url: storeFolder.url.appending(path: "Library.sqlite"))
            indexer = LibraryIndexer(store: store, extractor: StubExtractor())
            let trash = trashFolder.url
            operations = FileOperations(store: store, indexer: indexer) { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
            }
        }

        var prefix: String { MountedVolume.relative(folder.path, to: "/System/Volumes/Data") + "/" }

        func index() async throws -> VolumeID {
            try #require(try await indexer.index(path: folder.path).volumeID)
        }

        func instance(_ name: String, volume: VolumeID) async throws -> FileInstance {
            let path = try #require(RelativePath(string: prefix + name))
            return try #require(try await store.instance(volume: volume, path: path))
        }

        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.url.appending(path: name).path) }
    }

    @Test("A rename changes the file on disk and its row, and keeps its asset")
    func rename() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("IMG_1.jpg", randomData(2048, seed: 1))
        let volume = try await fixture.index()
        let file = try await fixture.instance("IMG_1.jpg", volume: volume)

        let renamed = try await fixture.operations.rename(file.id, to: "Beach.jpg")
        #expect(renamed.map(\.path.name) == ["Beach.jpg"])
        #expect(fixture.exists("Beach.jpg") && !fixture.exists("IMG_1.jpg"))
        let row = try #require(try await fixture.store.fileInstances([file.id]).first)
        #expect(row.path.name == "Beach.jpg" && row.assetID == file.assetID)

        // A rescan sees nothing new: same name, size and modified time.
        let report = try await fixture.indexer.index(path: fixture.folder.path)
        #expect(report.scan.added == 0 && report.scan.removed == 0)
    }

    @Test("A rename never replaces another file, and a change of case alone works")
    func renameRefusals() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("a.jpg", randomData(2048, seed: 1))
        try fixture.folder.write("b.jpg", randomData(2048, seed: 2))
        let volume = try await fixture.index()
        let file = try await fixture.instance("a.jpg", volume: volume)

        await #expect(throws: FileOperationError.nameTaken("b.jpg")) {
            try await fixture.operations.rename(file.id, to: "b.jpg")
        }
        #expect(fixture.exists("a.jpg") && fixture.exists("b.jpg"))

        try await fixture.operations.rename(file.id, to: "A.jpg")
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
        #expect(names.contains("A.jpg") && !names.contains("a.jpg"))
    }

    @Test("A typed name is checked before anything is touched")
    func validation() throws {
        let original = RelativePath(directory: "", name: "IMG_1.jpg")
        #expect(try FileOperations.validate("  Beach.heic ", for: original, kind: .photo) == "Beach.heic")
        for bad in ["", "a/b.jpg", "a:b.jpg", ".hidden.jpg", "notes.txt", "clip.mov"] {
            #expect(throws: FileOperationError.self) { try FileOperations.validate(bad, for: original, kind: .photo) }
        }
    }

    @Test("Renaming a pair's file renames its partner, so they stay paired")
    func renamePair() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("IMG_8.jpg", randomData(2048, seed: 1))
        try fixture.folder.write("IMG_8.dng", randomData(2048, seed: 2))
        let volume = try await fixture.index()
        let jpeg = try await fixture.instance("IMG_8.jpg", volume: volume)
        #expect(try await fixture.store.pairCompanions(of: jpeg.id).count == 1)

        let renamed = try await fixture.operations.rename(jpeg.id, to: "Sunset.jpg")
        #expect(Set(renamed.map(\.path.name)) == ["Sunset.jpg", "Sunset.dng"])
        #expect(fixture.exists("Sunset.jpg") && fixture.exists("Sunset.dng"))
        #expect(try await fixture.store.pairCompanions(of: jpeg.id).map(\.path.name) == ["Sunset.dng"])
    }

    @Test("A pair is never left half renamed")
    func renamePairRollsBack() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("IMG_8.jpg", randomData(2048, seed: 1))
        try fixture.folder.write("IMG_8.dng", randomData(2048, seed: 2))
        let volume = try await fixture.index()
        let jpeg = try await fixture.instance("IMG_8.jpg", volume: volume)
        // Not a photo, so not indexed, but it holds the partner's new name.
        try fixture.folder.write("Sunset.dng.txt")
        try fixture.folder.move("Sunset.dng.txt", to: "Sunset.dng")

        await #expect(throws: FileOperationError.nameTaken("Sunset.dng")) {
            try await fixture.operations.rename(jpeg.id, to: "Sunset.jpg")
        }
        #expect(fixture.exists("IMG_8.jpg") && fixture.exists("IMG_8.dng") && !fixture.exists("Sunset.jpg"))
        #expect(try await fixture.store.fileInstances([jpeg.id]).first?.path.name == "IMG_8.jpg")
    }

    @Test("Move to Trash takes the file away and its row, and a collapsed pair goes whole")
    func trash() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("one.jpg", randomData(2048, seed: 1))
        try fixture.folder.write("IMG_8.jpg", randomData(2048, seed: 2))
        try fixture.folder.write("IMG_8.dng", randomData(2048, seed: 3))
        let volume = try await fixture.index()
        let one = try await fixture.instance("one.jpg", volume: volume)
        let jpeg = try await fixture.instance("IMG_8.jpg", volume: volume)

        let report = await fixture.operations.moveToTrash([one.id, jpeg.id], companions: [jpeg.id])
        #expect(report.failures.isEmpty)
        #expect(report.trashed.count == 3)
        #expect(!fixture.exists("one.jpg") && !fixture.exists("IMG_8.jpg") && !fixture.exists("IMG_8.dng"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.trashFolder.path).count == 3)
        #expect(try await fixture.store.instances(volume: volume, directory: String(fixture.prefix.dropLast())).isEmpty)
    }

    @Test("A file that changed since it was read stays where it is")
    func trashRefusesChangedFile() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("one.jpg", randomData(2048, seed: 1))
        let volume = try await fixture.index()
        let one = try await fixture.instance("one.jpg", volume: volume)
        try fixture.folder.write("one.jpg", randomData(4096, seed: 9))

        let report = await fixture.operations.moveToTrash([one.id])
        #expect(report.trashed.isEmpty)
        #expect(report.failures.map(\.1) == [.changedOnDisk])
        #expect(fixture.exists("one.jpg"))
        #expect(try await fixture.store.fileInstances([one.id]).count == 1)
    }

    @Test("Nothing changes on a volume that isn't connected")
    func offline() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("one.jpg", randomData(2048, seed: 1))
        let volume = try await fixture.index()
        let one = try await fixture.instance("one.jpg", volume: volume)
        // A second library over the same rows, with no volume connected.
        let disconnected = FileOperations(
            store: fixture.store, indexer: LibraryIndexer(store: fixture.store, extractor: StubExtractor()))

        await #expect(throws: FileOperationError.offline) { try await disconnected.rename(one.id, to: "two.jpg") }
        let report = await disconnected.moveToTrash([one.id])
        #expect(report.failures.map(\.1) == [.offline])
        #expect(fixture.exists("one.jpg"))
    }

    @Test("An injected failure leaves the file and its row as they were")
    func injectedFailure() async throws {
        let fixture = try Fixture()
        try fixture.folder.write("one.jpg", randomData(2048, seed: 1))
        var options = IndexOptions()
        options.faults = { operation, _ in operation == .modify ? .fail(code: EIO) : nil }
        let indexer = LibraryIndexer(store: fixture.store, extractor: StubExtractor(), options: options)
        let volume = try #require(try await indexer.index(path: fixture.folder.path).volumeID)
        let one = try await fixture.instance("one.jpg", volume: volume)
        let operations = FileOperations(store: fixture.store, indexer: indexer) { _ in Issue.record("Trashed") }

        await #expect(throws: FileOperationError.system(code: EIO)) { try await operations.rename(one.id, to: "two.jpg") }
        #expect(await operations.moveToTrash([one.id]).failures.map(\.1) == [.system(code: EIO)])
        #expect(fixture.exists("one.jpg"))
        #expect(try await fixture.store.fileInstances([one.id]).first?.path.name == "one.jpg")
    }
}
