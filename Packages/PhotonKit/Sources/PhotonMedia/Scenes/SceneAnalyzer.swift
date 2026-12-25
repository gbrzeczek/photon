import Foundation
import PhotonCore
import PhotonIndex
import Vision
import os

/// Finds similar scenes and near-duplicates. Each photo's small thumbnail goes through Vision once, for
/// a feature print and an aesthetics score, and grouping then works from the library alone.
///
/// Thumbnails are on the internal disk, so nothing here reads a user's drive, and all of it works while
/// a volume is offline. Only the thumbnails differ between runs, so a library analyzes each photo once.
public final class SceneAnalyzer: Sendable {
    /// Vision's feature print revision, pinned, so a new macOS can't change what distances mean. Stored
    /// with each print: a new revision analyzes everything again.
    public static let revision = 2

    private let store: LibraryStore
    private let packs: ThumbnailPackStore
    private static let signposter = OSSignposter(subsystem: Signposts.subsystem, category: "Scenes")

    public init(store: LibraryStore, packs: ThumbnailPackStore) {
        self.store = store
        self.packs = packs
    }

    public struct Report: Sendable, Hashable {
        public var analyzed = 0
        public var failed = 0
        public var grouping: SceneGroupingReport?
        public var seconds = 0.0
        public var outcome = IndexOutcome.completed
        public init() {}
    }

    /// Analyzes what's pending, then groups. Grouping runs when anything was analyzed, or when
    /// `groupsAnyway` asks, for a library whose last run may have stopped before grouping.
    public func run(
        batchSize: Int = 32, groupsAnyway: Bool = false,
        progress: (@Sendable (Report) -> Void)? = nil
    ) async throws -> Report {
        var report = Report()
        let clock = ContinuousClock()
        let start = clock.now
        do {
            var cursor: AssetID?
            while true {
                try Task.checkCancellation()
                let page = try await store.pendingSceneAnalysis(revision: Self.revision, after: cursor, limit: batchSize)
                guard let last = page.last else { break }
                cursor = last.assetID
                let interval = Self.signposter.beginInterval("Analyze batch", "\(page.count) photos")
                let records = try await analyze(page)
                Self.signposter.endInterval("Analyze batch", interval)
                try await store.recordScenePrints(records)
                report.analyzed += records.count
                report.failed += records.filter { $0.print == nil }.count
                report.seconds = (clock.now - start) / .seconds(1)
                progress?(report)
            }
            if report.analyzed > 0 || groupsAnyway {
                try Task.checkCancellation()
                let interval = Self.signposter.beginInterval("Group")
                report.grouping = try await store.groupScenes(revision: Self.revision)
                Self.signposter.endInterval("Group", interval)
            }
        } catch is CancellationError {
            report.outcome = .cancelled
        }
        report.seconds = (clock.now - start) / .seconds(1)
        return report
    }

    /// A few at a time, which keeps the Neural Engine busy without queueing a whole batch on it.
    private func analyze(_ jobs: [SceneAnalysisJob]) async throws -> [ScenePrintRecord] {
        try await withThrowingTaskGroup(of: ScenePrintRecord?.self) { group in
            var records: [ScenePrintRecord] = []
            var next = 0
            func add() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask { try await self.analyze(job) }
            }
            for _ in 0..<4 { add() }
            while let record = try await group.next() {
                if let record { records.append(record) }
                add()
            }
            return records
        }
    }

    private func analyze(_ job: SceneAnalysisJob) async throws -> ScenePrintRecord? {
        try Task.checkCancellation()
        guard let data = packs.readBlocking(job.thumbnail) else {
            // Its bytes are gone, so it's made again, and analyzed after that.
            try await store.dropThumbnail(asset: job.assetID, at: job.thumbnail)
            return nil
        }
        let measured = await Self.measure(data)
        return ScenePrintRecord(
            assetID: job.assetID, thumbnail: job.thumbnail, revision: Self.revision, print: measured?.print,
            aesthetics: measured?.aesthetics, isUtility: measured?.isUtility ?? false)
    }

    /// A feature print and Vision's aesthetics scores for one encoded image. Nil when Vision can't read it.
    static func measure(_ data: Data) async -> (print: [Float], aesthetics: Float, isUtility: Bool)? {
        do {
            let observation = try await GenerateImageFeaturePrintRequest(.revision2).perform(on: data)
            let print: [Float]
            switch observation.elementType {
            case .float:
                print = observation.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            case .double:
                print = observation.data.withUnsafeBytes { $0.bindMemory(to: Double.self).map { Float($0) } }
            @unknown default:
                return nil
            }
            guard print.count == observation.elementCount, ScenePrints.normalized(print) != nil else { return nil }
            let scores = try? await CalculateImageAestheticsScoresRequest().perform(on: data)
            return (print, scores?.overallScore ?? 0, scores?.isUtility ?? false)
        } catch {
            return nil
        }
    }
}
