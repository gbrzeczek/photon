import Foundation
internal import GRDB

/// A photo to analyze, from its small thumbnail on the internal disk. No original is read.
public struct SceneAnalysisJob: Hashable, Sendable {
    public var assetID: AssetID
    public var thumbnail: ThumbnailLocation
}

/// What Vision made of one thumbnail.
public struct ScenePrintRecord: Sendable {
    public var assetID: AssetID
    /// The thumbnail analyzed. A record for one that's since been replaced is dropped.
    public var thumbnail: ThumbnailLocation
    public var revision: Int
    /// The feature print, or nil when Vision couldn't analyze the thumbnail, so it isn't tried again.
    public var print: [Float]?
    public var aesthetics: Float?
    public var isUtility: Bool

    public init(
        assetID: AssetID, thumbnail: ThumbnailLocation, revision: Int, print: [Float]?, aesthetics: Float?,
        isUtility: Bool
    ) {
        self.assetID = assetID
        self.thumbnail = thumbnail
        self.revision = revision
        self.print = print
        self.aesthetics = aesthetics
        self.isUtility = isUtility
    }
}

/// What scene grouping changed.
public struct SceneGroupingReport: Hashable, Sendable {
    public var added = 0
    public var removed = 0
    /// Photos in a scene stack after the run, covers included.
    public var stacked = 0
    public var stacks = 0
    public var compared = 0
    public init() {}
}

extension LibraryStore {
    // MARK: Analysis

    /// Photos whose thumbnails are complete and that have no print of this revision, in asset order.
    /// Works offline, since it needs only the library and the thumbnail packs.
    public func pendingSceneAnalysis(revision: Int, after: AssetID?, limit: Int) async throws -> [SceneAnalysisJob] {
        try await pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT a.id, t.pack_id, t.byte_offset, t.byte_count, t.width, t.height
                    FROM assets a
                    JOIN thumbnails t ON t.asset_id = a.id AND t.tier = ?
                    LEFT JOIN scene_prints p ON p.asset_id = a.id
                    WHERE a.id > ? AND a.kind = ? AND a.thumbnail_state = ?
                        AND (p.asset_id IS NULL OR p.revision != ?)
                    ORDER BY a.id LIMIT ?
                    """,
                arguments: [
                    ThumbnailTier.small.rawValue, after?.rawValue ?? 0, MediaKind.photo.rawValue,
                    ThumbnailState.complete.rawValue, revision, limit,
                ]
            ).map { row in
                SceneAnalysisJob(
                    assetID: AssetID(rawValue: row[0]),
                    thumbnail: ThumbnailLocation(
                        tier: .small, packID: row[1], offset: row[2], length: row[3], width: row[4], height: row[5]))
            }
        }
    }

    /// How many photos `pendingSceneAnalysis` would return in all.
    public func sceneAnalysisBacklog(revision: Int) async throws -> Int {
        try await pool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM assets a
                    JOIN thumbnails t ON t.asset_id = a.id AND t.tier = ?
                    LEFT JOIN scene_prints p ON p.asset_id = a.id
                    WHERE a.kind = ? AND a.thumbnail_state = ? AND (p.asset_id IS NULL OR p.revision != ?)
                    """,
                arguments: [
                    ThumbnailTier.small.rawValue, MediaKind.photo.rawValue, ThumbnailState.complete.rawValue, revision,
                ]) ?? 0
        }
    }

    /// Stores prints in one transaction. Returns how many were stored.
    @discardableResult
    public func recordScenePrints(_ records: [ScenePrintRecord]) async throws -> Int {
        guard !records.isEmpty else { return 0 }
        // The arithmetic happens before the write, so the single writer isn't held for it.
        let encoded = records.map { record -> (print: Data?, sketch: Data?) in
            guard let print = record.print.flatMap(ScenePrints.normalized) else { return (nil, nil) }
            return (ScenePrints.encode(print), ScenePrints.encode(ScenePrints.sketch(of: print)))
        }
        return try await pool.write { db in
            var stored = 0
            for (record, values) in zip(records, encoded) {
                // The content may have changed while Vision looked at its old thumbnail.
                let isCurrent = try Bool.fetchOne(
                    db,
                    sql: "SELECT 1 FROM thumbnails WHERE asset_id = ? AND tier = ? AND pack_id = ? AND byte_offset = ?",
                    arguments: [
                        record.assetID.rawValue, ThumbnailTier.small.rawValue, record.thumbnail.packID,
                        record.thumbnail.offset,
                    ]) ?? false
                guard isCurrent else { continue }
                try db.execute(
                    sql: """
                        INSERT OR REPLACE INTO scene_prints (asset_id, revision, print, sketch, aesthetics, is_utility)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        record.assetID.rawValue, record.revision, values.print, values.sketch,
                        record.aesthetics.map { Double($0) }, record.isUtility,
                    ])
                stored += 1
            }
            return stored
        }
    }

    // MARK: Identity hooks

    /// The content changed, so its print describes something else.
    static func invalidateScenePrint(of asset: AssetID, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM scene_prints WHERE asset_id = ?", arguments: [asset.rawValue])
    }

    /// Identical content, so `source`'s print serves `target` if it has none.
    static func moveScenePrint(from source: AssetID, to target: AssetID, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE OR IGNORE scene_prints SET asset_id = ? WHERE asset_id = ?",
            arguments: [target.rawValue, source.rawValue])
    }

    // MARK: Grouping

    /// Finds similar scenes and near-duplicates among analyzed photos, and writes only the stacks that
    /// differ from those stored, so an unchanged library writes nothing. Reads nothing but the library.
    ///
    /// Takes a second or two at 100k photos, off the main thread. Prints are loaded only for photos with
    /// a candidate, so memory follows how many photos look alike, not the library's size.
    @discardableResult
    public func groupScenes(revision: Int, now: Date = Date()) async throws -> SceneGroupingReport {
        let (items, sketches) = try await sceneItems(revision: revision)
        let pairs = SceneGrouping.candidates(items, sketches: sketches)
        let prints = try await scenePrints(of: Set(pairs.flatMap { [Int($0.first), Int($0.second)] }), items: items)
        let wanted = SceneGrouping.stacks(items, pairs: pairs) { a, b in
            guard let left = prints[a], let right = prints[b] else { return nil }
            return ScenePrints.distanceSquared(left[...], right[...]).squareRoot()
        }
        var report = try await writeSceneStacks(wanted, now: now)
        report.compared = pairs.count
        return report
    }

    /// Analyzed photos that can join a scene: still in some folder, and not hidden behind a pair's cover.
    private func sceneItems(revision: Int) async throws -> ([SceneGrouping.Item], [Float]) {
        try await pool.read { db in
            var items: [SceneGrouping.Item] = []
            var sketches: [Float] = []
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT p.asset_id, p.sketch, p.aesthetics, p.is_utility, a.capture_date_ms, a.width, a.height,
                        a.is_favorite
                    FROM scene_prints p JOIN assets a ON a.id = p.asset_id
                    WHERE p.revision = ? AND p.sketch IS NOT NULL AND a.kind = ?
                        AND EXISTS (SELECT 1 FROM file_instances f WHERE f.asset_id = p.asset_id)
                        AND NOT EXISTS (
                            SELECT 1 FROM stack_members m JOIN stacks s ON s.id = m.stack_id
                            WHERE m.asset_id = p.asset_id AND s.kind IN (?, ?)
                                AND s.cover_asset_id IS NOT p.asset_id)
                    ORDER BY p.asset_id
                    """,
                arguments: [
                    revision, MediaKind.photo.rawValue, StackKind.rawAndJPEG.rawValue, StackKind.livePhoto.rawValue,
                ])
            while let row = try rows.next() {
                let sketch = ScenePrints.decode(row[1])
                guard sketch.count == ScenePrints.sketchLength else { continue }
                let width: Int = row[5] ?? 0
                let height: Int = row[6] ?? 0
                items.append(
                    SceneGrouping.Item(
                        asset: row[0], capture: row[4],
                        shape: min(width, height) > 0 ? Float(max(width, height)) / Float(min(width, height)) : 0,
                        pixels: width * height, isFavorite: row[7], aesthetics: Float(row[2] as Double? ?? 0),
                        isUtility: row[3]))
                sketches += sketch.map(Float.init)
            }
            return (items, sketches)
        }
    }

    /// Full prints for the items at `indices`, in batches.
    private func scenePrints(of indices: Set<Int>, items: [SceneGrouping.Item]) async throws -> [Int: [Float16]] {
        guard !indices.isEmpty else { return [:] }
        let sorted = indices.sorted()
        return try await pool.read { db in
            var prints: [Int: [Float16]] = [:]
            prints.reserveCapacity(sorted.count)
            var start = 0
            while start < sorted.count {
                let batch = sorted[start..<min(sorted.count, start + 500)]
                let indexOf = Dictionary(uniqueKeysWithValues: batch.map { (items[$0].asset, $0) })
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT asset_id, print FROM scene_prints WHERE asset_id IN (\(databaseQuestionMarks(count: batch.count)))",
                    arguments: StatementArguments(batch.map { items[$0].asset }))
                while let row = try rows.next() {
                    guard let index = indexOf[row[0]], let data: Data = row[1] else { continue }
                    prints[index] = ScenePrints.decode(data)
                }
                start += batch.count
            }
            return prints
        }
    }

    private func writeSceneStacks(_ wanted: [StackPairing.Stack], now: Date) async throws -> SceneGroupingReport {
        try await pool.write { db in
            var report = SceneGroupingReport()
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT s.id, s.kind, s.cover_asset_id, m.asset_id FROM stacks s
                    JOIN stack_members m ON m.stack_id = s.id
                    WHERE s.kind IN (?, ?) ORDER BY s.id, m.position
                    """,
                arguments: [StackKind.similarScene.rawValue, StackKind.nearDuplicate.rawValue])
            var grouped: [Int64: (kind: Int, cover: Int64?, members: [Int64])] = [:]
            for row in rows {
                let id: Int64 = row[0]
                grouped[id, default: (row[1], row[2], [])].members.append(row[3])
            }
            let wantedSet = Set(wanted)
            var stored = Set<StackPairing.Stack>()
            for (id, stack) in grouped.sorted(by: { $0.key < $1.key }) {
                if let kind = StackKind(rawValue: stack.kind), let cover = stack.cover {
                    let key = StackPairing.Stack(kind: kind, members: [cover] + stack.members.filter { $0 != cover })
                    if wantedSet.contains(key), stored.insert(key).inserted { continue }
                }
                try db.execute(sql: "DELETE FROM stacks WHERE id = ?", arguments: [id])
                report.removed += 1
            }
            // Stacks that survived hold none of the new stacks' members, since each asset is in one
            // wanted stack at most.
            for stack in wanted where !stored.contains(stack) {
                // Assets merged or removed since they were read are left out.
                let marks = databaseQuestionMarks(count: stack.members.count)
                let existing = Set(
                    try Int64.fetchAll(
                        db, sql: "SELECT id FROM assets WHERE id IN (\(marks))",
                        arguments: StatementArguments(stack.members)))
                let members = stack.members.filter(existing.contains)
                guard members.count >= 2, members[0] == stack.members[0] else { continue }
                try db.execute(
                    sql: "INSERT INTO stacks (kind, cover_asset_id, created_at) VALUES (?, ?, ?)",
                    arguments: [stack.kind.rawValue, members[0], now.timeIntervalSince1970])
                let id = db.lastInsertedRowID
                for (position, member) in members.enumerated() {
                    try db.execute(
                        sql: "INSERT INTO stack_members (stack_id, asset_id, position) VALUES (?, ?, ?)",
                        arguments: [id, member, position])
                }
                report.added += 1
            }
            report.stacks = wanted.count
            report.stacked = wanted.reduce(0) { $0 + $1.members.count }
            return report
        }
    }
}
