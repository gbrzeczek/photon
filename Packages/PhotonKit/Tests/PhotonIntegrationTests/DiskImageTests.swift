import Foundation
import PhotonCore
import PhotonIndex
import PhotonMedia
import PhotonTestSupport
import Synchronization
import Testing

/// Indexing on real exFAT volumes through FSKit, the same driver as the T7 Touch, with no real drive
/// anywhere near it. A forced detach shows what a process sees when a cable is pulled, though not a real
/// failure's delays. No physical pull is ever part of testing: see docs/PLAN.md, Removable media checks.
@Suite("exFAT disk images", .serialized, .usesDiskImages, .timeLimit(.minutes(10)))
struct DiskImageTests {
    final class Fixture: Sendable {
        let directory: URL
        let store: LibraryStore
        let paths = PathRecorder()

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appending(path: "photon-images-\(UUID().uuidString)").resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            store = try LibraryStore(url: directory.appending(path: "library/Library.sqlite"))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func image(name: String = "image", label: String, megabytes: Int = 64) async throws -> DiskImage {
            try await DiskImage.create(in: directory, name: name, label: label, megabytes: megabytes)
        }

        func indexer(configure: (inout IndexOptions) -> Void = { _ in }) -> LibraryIndexer {
            var options = IndexOptions()
            configure(&options)
            return LibraryIndexer(
                store: store, extractor: MediaMetadataReader(), options: options, observer: paths.record)
        }

        /// An indexer slow enough that a test can reliably act in the middle of its run.
        func slowIndexer(configure: (inout IndexOptions) -> Void = { _ in }) -> LibraryIndexer {
            var options = IndexOptions()
            options.batchSize = 16
            configure(&options)
            return LibraryIndexer(store: store, extractor: SlowExtractor(), options: options, observer: paths.record)
        }
    }

    /// Adds a few milliseconds per file, on the I/O thread, as a slower drive would.
    struct SlowExtractor: MetadataExtracting {
        func metadata(kind: MediaKind, fileExtension: String, from source: any ByteSource) throws -> MediaMetadata? {
            Thread.sleep(forTimeInterval: 0.01)
            return try MediaMetadataReader().metadata(kind: kind, fileExtension: fileExtension, from: source)
        }
    }

    final class PathRecorder: Sendable {
        private let storage = Storage()
        let record: @Sendable (String) -> Void

        private final class Storage: Sendable { let paths = Mutex<Set<String>>([]) }

        init() {
            let storage = self.storage
            record = { path in
                if !path.hasSuffix("/") { _ = storage.paths.withLock { $0.insert(path) } }
            }
        }

        func take() -> Set<String> {
            storage.paths.withLock { paths in
                defer { paths.removeAll() }
                return paths
            }
        }
    }

    private func populate(_ mountPoint: String, count: Int, averageBytes: Int = 0, seed: UInt64 = 1) async throws -> SyntheticLibrary.Manifest {
        var options = SyntheticLibrary.Options()
        options.fileCount = count
        options.averageBytes = averageBytes
        options.seed = seed
        options.filesPerFolder = 50
        return try await SyntheticLibrary(options: options).generateOffThePool(at: URL(fileURLWithPath: mountPoint))
    }

    @Test("Indexes a library, then rescans touch only what changed")
    func rescansTouchOnlyChanges() async throws {
        let fixture = try Fixture()
        let image = try await fixture.image(label: "PHOTONSCAN")
        defer { image.ensureDetached() }
        let mountPoint = try await image.attach()
        let manifest = try await populate(mountPoint, count: 300, averageBytes: 40_000)
        let indexer = fixture.indexer()

        let first = try await indexer.index(path: mountPoint)
        #expect(first.outcome == .completed)
        #expect(first.isNewVolume)
        #expect(first.scan.added == 300)
        #expect(first.processed == 300)
        #expect(first.failed == 0)
        #expect(try await fixture.store.assetCount() == manifest.uniqueContent)
        _ = fixture.paths.take()

        let quiet = try await indexer.index(path: mountPoint)
        #expect(quiet.scan.unchanged == 300)
        #expect(quiet.processed == 0)
        #expect(fixture.paths.take().isEmpty)

        let base = URL(fileURLWithPath: mountPoint)
        let photos = manifest.files.filter { $0.hasSuffix(".JPG") && !$0.contains("COPY") }
        let (edited, deleted, moved) = (photos[3], photos[5], photos[7])
        let handle = try FileHandle(forWritingTo: base.appending(path: edited))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("appended".utf8))
        try handle.close()
        try FileManager.default.removeItem(at: base.appending(path: deleted))
        let movedTarget = "DCIM/MOVED/renamed.JPG"
        try FileManager.default.createDirectory(
            at: base.appending(path: "DCIM/MOVED"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: base.appending(path: moved), to: base.appending(path: movedTarget))
        try SyntheticMedia.jpeg()?.write(to: base.appending(path: "DCIM/new.JPG"))

        let changed = try await indexer.index(path: mountPoint)

        #expect(changed.scan.modified == 1)
        #expect(changed.scan.added == 2)
        #expect(changed.scan.removed == 2)
        #expect(changed.scan.unchanged == 297)
        #expect(fixture.paths.take() == [edited, movedTarget, "DCIM/new.JPG"])
    }

    @Test("The library can't live on the volume being indexed")
    func refusesLibraryOnScannedVolume() async throws {
        let fixture = try Fixture()
        let image = try await fixture.image(label: "PHOTONLIB")
        defer { image.ensureDetached() }
        let mountPoint = try await image.attach()
        let store = try LibraryStore(url: URL(fileURLWithPath: mountPoint + "/lib/Library.sqlite"))
        let indexer = LibraryIndexer(store: store, extractor: MediaMetadataReader())
        await #expect(throws: IndexingError.libraryOnScannedVolume) { _ = try await indexer.index(path: mountPoint) }
    }

    @Test("A remount at a different path is the same volume, and nothing is read again")
    func remountAtNewPath() async throws {
        let fixture = try Fixture()
        let image = try await fixture.image(label: "PHOTONMOVE")
        defer { image.ensureDetached() }
        let mountPoint = try await image.attach()
        _ = try await populate(mountPoint, count: 40)
        let indexer = fixture.indexer()
        let first = try await indexer.index(path: mountPoint)
        try await image.detach()
        indexer.volumeDidUnmount(mountPoint: mountPoint)
        _ = fixture.paths.take()

        let other = try await image.attach(mountPoint: fixture.directory.appending(path: "elsewhere"))
        #expect(other != mountPoint)
        let second = try await indexer.index(path: other)

        #expect(second.volumeID == first.volumeID)
        #expect(!second.isNewVolume)
        #expect(second.scan.unchanged == 40)
        #expect(second.processed == 0)
        #expect(fixture.paths.take().isEmpty)
    }

    @Test("A clone that has diverged gets its own row, and shared content keeps one asset")
    func divergedClone() async throws {
        let fixture = try Fixture()
        let image = try await fixture.image(label: "PHOTONDIV")
        defer { image.ensureDetached() }
        let mountPoint = try await image.attach()
        let manifest = try await populate(mountPoint, count: 20)
        let indexer = fixture.indexer()
        let first = try await indexer.index(path: mountPoint)
        try await image.detach()
        indexer.volumeDidUnmount(mountPoint: mountPoint)

        let clone = try await image.clone(to: fixture.directory.appending(path: "diverged.dmg"))
        defer { clone.ensureDetached() }
        let cloneMount = try await clone.attach()
        // Rearranging every file means the sample no longer matches by path.
        let base = URL(fileURLWithPath: cloneMount)
        try FileManager.default.moveItem(at: base.appending(path: "DCIM"), to: base.appending(path: "Rearranged"))

        let second = try await indexer.index(path: cloneMount)

        #expect(second.isNewVolume)
        #expect(second.volumeID != first.volumeID)
        #expect(second.identity.merged == 20)
        #expect(try await fixture.store.assetCount() == manifest.uniqueContent)
    }

    @Test("Pulling the drive mid-read stops the run calmly, and the next mount finishes the job")
    func forcedDetach() async throws {
        let fixture = try Fixture()
        let image = try await fixture.image(label: "PHOTONPULL")
        defer { image.ensureDetached() }
        let mountPoint = try await image.attach()
        _ = try await populate(mountPoint, count: 600)
        try await image.detach()
        let mounted = try await image.attach()

        let store = fixture.store
        let indexer = fixture.slowIndexer()
        let run = Task { try await indexer.index(path: mounted) }
        #expect(
            try await waitFor {
                let summary = try await store.volumeSummaries().first
                return (summary?.fileCount ?? 0) == 600 && (summary?.pendingCount ?? 600) < 590
            })
        try await image.detach(force: true)

        let report = try await run.value
        #expect(report.outcome == .volumeOffline)
        let summary = try #require(try await store.volumeSummaries().first)
        #expect(summary.failedCount == 0)
        #expect(summary.fileCount == 600)
        #expect(summary.pendingCount > 0)

        let remounted = try await image.attach()
        let resumed = try await indexer.index(path: remounted)
        #expect(resumed.outcome == .completed)
        #expect(resumed.volumeID == report.volumeID)
        #expect(resumed.scan.added == 0)
        #expect(try await store.volumeSummaries().first?.pendingCount == 0)
        #expect(try await store.volumeSummaries().first?.failedCount == 0)
    }

    @Test("A refused unmount is a false alarm, and work carries on")
    func refusedUnmount() async throws {
        let fixture = try Fixture()
        let image = try await fixture.image(label: "PHOTONBUSY")
        defer { image.ensureDetached() }
        let mountPoint = try await image.attach()
        let manifest = try await populate(mountPoint, count: 300)
        try await image.detach()
        let mounted = try await image.attach()

        // Another app holds a file open, so the unmount below can't succeed.
        let holder = try FileHandle(forReadingFrom: URL(fileURLWithPath: mounted).appending(path: manifest.files[0]))
        defer { try? holder.close() }

        let store = fixture.store
        let indexer = fixture.slowIndexer { $0.unmountGracePeriod = .milliseconds(500) }
        let run = Task { try await indexer.index(path: mounted) }
        #expect(
            try await waitFor {
                let summary = try await store.volumeSummaries().first
                return (summary?.pendingCount ?? 0) > 0 && (summary?.pendingCount ?? 0) < 290
            })

        indexer.volumeWillUnmount(mountPoint: mounted)
        await #expect(throws: (any Error).self) { try await image.detach() }

        let report = try await run.value
        #expect(report.outcome == .completed)
        #expect(try await store.volumeSummaries().first?.pendingCount == 0)
    }

    private func waitFor(_ condition: @Sendable () async throws -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        while clock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}
