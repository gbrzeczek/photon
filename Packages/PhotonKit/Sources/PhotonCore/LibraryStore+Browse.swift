import Foundation
internal import GRDB

extension LibraryStore {
    /// Runs a sorted query. The rows come back unsorted and are sorted here on plain integers or bytes,
    /// because that takes milliseconds at 100k rows and an `ORDER BY` over this join doesn't.
    /// Run it off the main thread: the cost grows with the folder.
    public func browse(_ scope: BrowseScope, sort: BrowseSort) async throws -> BrowseResult {
        try await browse(.folder(scope), sort: sort)
    }

    /// Runs a sorted query over any source, filtered by a search and with stacks collapsed unless asked.
    ///
    /// With `held`, `sort` is put off: rows in `held` keep its order, and the rest follow in the order they
    /// entered the library. While files are being read, their dates change, and sorting would move them.
    public func browse(
        _ source: BrowseSource, sort: BrowseSort, options: BrowseOptions = BrowseOptions(),
        holding held: BrowseResult? = nil
    ) async throws -> BrowseResult {
        // Held rows need no sort key of their own, so they take the cheapest one.
        let key = held == nil ? sort.key : .size
        let usesNames = key == .name || key == .type
        let search = SearchQuery(options.search)
        let raw = try await pool.read { db in
            let filter = AssetFilter.and([
                try AssetFilter.source(source, db), AssetFilter.search(search),
                options.showsHidden ? .everything : try AssetFilter.notHidden(db),
                options.kind.map { AssetFilter.only($0, collapsingStacks: !options.expandsStacks) } ?? .everything,
            ])
            let columns = BrowseColumns.fetchSQL(filter: filter, names: usesNames)
            var columnsOut = BrowseColumns()
            let rows = try Row.fetchCursor(db, sql: columns.sql, arguments: StatementArguments(columns.arguments))
            while let row = try rows.next() { columnsOut.append(row, names: usesNames, sort: key) }
            if !options.expandsStacks {
                columnsOut.stacks = try StackMap.fetch(
                    db, open: Set(options.openStacks.map(\.rawValue)), scenes: options.stacksScenes)
            }
            return columnsOut
        }
        return raw.sorted(by: sort, preferring: options.preferredVolumes, holding: held)
    }

    /// Full rows, in the order of `instances`. Bounded by the caller's page size.
    public func browseRows(instances: [Int64]) async throws -> [BrowseRow] {
        guard !instances.isEmpty else { return [] }
        return try await pool.read { db in
            let marks = databaseQuestionMarks(count: instances.count)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT f.*, a.kind, a.width, a.height, a.capture_date_ms, a.capture_utc_offset_min,
                        a.duration_seconds, a.rotation
                    FROM file_instances f JOIN assets a ON a.id = f.asset_id
                    WHERE f.id IN (\(marks))
                    """,
                arguments: StatementArguments(instances))
            var byID: [Int64: BrowseRow] = [:]
            byID.reserveCapacity(rows.count)
            for row in rows {
                let date: Int64? = row["capture_date_ms"]
                let id: Int64 = row["id"]
                byID[id] = BrowseRow(
                    assetID: AssetID(rawValue: row["asset_id"]),
                    instanceID: FileInstanceID(rawValue: id),
                    volumeID: VolumeID(rawValue: row["volume_id"]),
                    path: RelativePath(directory: row["directory"], name: row["name"]),
                    size: row["size"],
                    modifiedTime: FileTimestamp(nanoseconds: row["modified_ns"]),
                    kind: MediaKind(rawValue: row["kind"]) ?? .photo,
                    pixelWidth: row["width"], pixelHeight: row["height"],
                    captureDate: date.map {
                        CaptureDate(wallClockMilliseconds: $0, utcOffsetMinutes: row["capture_utc_offset_min"])
                    },
                    durationSeconds: row["duration_seconds"],
                    quarterTurns: row["rotation"])
            }
            return instances.compactMap { byID[$0] }
        }
    }

    /// Instances in `scope` whose names start with `prefix`, ignoring case, best match first.
    /// For jumping to a typed name.
    public func instances(in scope: BrowseScope, namePrefix prefix: String, limit: Int) async throws -> [Int64] {
        try await instances(in: .folder(scope), namePrefix: prefix, limit: limit)
    }

    /// Every root, and every folder holding indexed files, in path order.
    public func folders() async throws -> [BrowseFolder] {
        try await pool.read { db in
            var folders: [BrowseFolder] = []
            let roots = try Row.fetchAll(db, sql: "SELECT * FROM library_roots ORDER BY volume_id, relative_path")
                .map { $0.libraryRoot() }
            for root in roots {
                folders.append(BrowseFolder(volume: root.volumeID, path: root.relativePath, isRoot: true))
                let filter = BrowseColumns.filter(
                    BrowseScope(volume: root.volumeID, path: root.relativePath), alias: "f")
                let directories = try String.fetchAll(
                    db,
                    sql: "SELECT DISTINCT f.directory FROM file_instances f WHERE \(filter.sql) ORDER BY f.directory",
                    arguments: StatementArguments(filter.arguments))
                var seen = Set([root.relativePath])
                for directory in directories {
                    // Include folders that hold only folders, so the tree has no gaps.
                    var ancestors: [String] = []
                    var path = directory
                    while seen.insert(path).inserted {
                        ancestors.append(path)
                        guard let slash = path.lastIndex(of: "/") else { break }
                        path = String(path[..<slash])
                    }
                    folders += ancestors.reversed().map {
                        BrowseFolder(volume: root.volumeID, path: $0, isRoot: false)
                    }
                }
            }
            return folders
        }
    }

    // MARK: Sessions

    public func session(for scope: BrowseScope) async throws -> BrowseSession? {
        try await session(for: .folder(scope))
    }

    public func session(for source: BrowseSource) async throws -> BrowseSession? {
        let key = SessionKey(source)
        return try await pool.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM sessions WHERE \(key.sql)", arguments: StatementArguments(key.arguments))
                .flatMap(Self.session)
        }
    }

    /// The source used last, to reopen at launch.
    public func latestSession() async throws -> BrowseSession? {
        try await pool.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM sessions ORDER BY updated_at DESC, id DESC LIMIT 1")
                .flatMap(Self.session)
        }
    }

    public func saveSession(_ session: BrowseSession, now: Date = Date()) async throws {
        let key = SessionKey(session.source)
        try await pool.write { db in
            // The anchor and the current item may have been merged away since they were read.
            let values: StatementArguments = [
                session.sort.key.rawValue, session.sort.ascending, session.viewMode, session.tileSize,
                session.anchor?.rawValue, session.anchorPosition, session.current?.rawValue, session.isViewerOpen,
                now.timeIntervalSince1970,
            ]
            try db.execute(
                sql: """
                    UPDATE sessions SET sort_key = ?, sort_ascending = ?, view_mode = ?, tile_size = ?,
                        anchor_asset_id = (SELECT id FROM assets WHERE id = ?), anchor_position = ?,
                        current_asset_id = (SELECT id FROM assets WHERE id = ?), viewer_open = ?, updated_at = ?
                    WHERE \(key.sql)
                    """,
                arguments: values + StatementArguments(key.arguments))
            guard db.changesCount == 0 else { return }
            // An album or tag deleted since leaves nothing to save against.
            if case .album(let album) = session.source,
                try Int.fetchOne(db, sql: "SELECT 1 FROM albums WHERE id = ?", arguments: [album.rawValue]) == nil
            {
                return
            }
            if case .tag(let tag) = session.source,
                try Int.fetchOne(db, sql: "SELECT 1 FROM tags WHERE id = ?", arguments: [tag.rawValue]) == nil
            {
                return
            }
            try db.execute(
                sql: """
                    INSERT INTO sessions
                        (volume_id, relative_path, album_id, tag_id, library_source,
                         sort_key, sort_ascending, view_mode, tile_size, anchor_asset_id,
                         anchor_position, current_asset_id, viewer_open, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?,
                        (SELECT id FROM assets WHERE id = ?), ?,
                        (SELECT id FROM assets WHERE id = ?), ?, ?)
                    """,
                arguments: StatementArguments(key.columns) + values)
        }
    }

    private static func session(_ row: Row) -> BrowseSession? {
        let anchor: Int64? = row["anchor_asset_id"]
        let current: Int64? = row["current_asset_id"]
        guard let source = SessionKey.source(row) else { return nil }
        return BrowseSession(
            source: source,
            sort: BrowseSort(
                key: SortKey(rawValue: row["sort_key"]) ?? .date, ascending: row["sort_ascending"]),
            viewMode: row["view_mode"], tileSize: row["tile_size"],
            anchor: anchor.map(AssetID.init(rawValue:)), anchorPosition: row["anchor_position"],
            current: current.map(AssetID.init(rawValue:)), isViewerOpen: row["viewer_open"])
    }
}

/// Which `sessions` row belongs to a source.
private struct SessionKey {
    var sql: String
    var arguments: [DatabaseValue]
    /// volume_id, relative_path, album_id, tag_id, library_source.
    var columns: [DatabaseValue]

    init(_ source: BrowseSource) {
        let null = DatabaseValue.null
        switch source {
        case .folder(let scope):
            sql = "volume_id = ? AND relative_path = ?"
            arguments = [scope.volume.rawValue.databaseValue, scope.path.databaseValue]
            columns = arguments + [null, null, null]
        case .album(let album):
            sql = "album_id = ?"
            arguments = [album.rawValue.databaseValue]
            columns = [null, null, album.rawValue.databaseValue, null, null]
        case .tag(let tag):
            sql = "tag_id = ?"
            arguments = [tag.rawValue.databaseValue]
            columns = [null, null, null, tag.rawValue.databaseValue, null]
        case .allItems, .favorites:
            let value = (source == .allItems ? 1 : 2).databaseValue
            sql = "library_source = ?"
            arguments = [value]
            columns = [null, null, null, null, value]
        }
    }

    static func source(_ row: Row) -> BrowseSource? {
        if let volume: Int64 = row["volume_id"], let path: String = row["relative_path"] {
            return .folder(BrowseScope(volume: VolumeID(rawValue: volume), path: path))
        }
        if let album: Int64 = row["album_id"] { return .album(AlbumID(rawValue: album)) }
        if let tag: Int64 = row["tag_id"] { return .tag(TagID(rawValue: tag)) }
        switch row["library_source"] as Int? {
        case 1: return .allItems
        case 2: return .favorites
        default: return nil
        }
    }
}

/// Unsorted query output, in plain arrays.
struct BrowseColumns: Sendable {
    private var assets: [Int64] = []
    private var instances: [Int64] = []
    private var aspects: [Float] = []
    private var colors: [UInt32] = []
    private var flags: [BrowseResult.Flags] = []
    private var durations: [Float] = []
    private var rotations: [UInt8] = []
    private var hasRotations = false
    private var volumes: [Int64] = []
    /// Stacks to collapse, or nil to show every member.
    var stacks: StackMap?
    /// One value per row for the numeric sorts.
    private var numericKeys: [Int64] = []
    /// Keys one after another for the text sorts, with where each row's starts.
    private var textKeys: [UInt8] = []
    private var textOffsets: [Int32] = []

    private static let defaultVideoAspect: Float = 16.0 / 9.0
    /// A panorama shouldn't take a whole row, or a slice leave a sliver.
    private static let aspectRange: ClosedRange<Float> = 0.25...4

    static func filter(_ scope: BrowseScope, alias: String) -> (sql: String, arguments: [DatabaseValue]) {
        if scope.path.isEmpty { return ("\(alias).volume_id = ?", [scope.volume.rawValue.databaseValue]) }
        // Ranges over the unique index rather than LIKE. "0" is the character after "/".
        return (
            "\(alias).volume_id = ? AND (\(alias).directory = ? OR (\(alias).directory >= ? AND \(alias).directory < ?))",
            [
                scope.volume.rawValue.databaseValue, scope.path.databaseValue, (scope.path + "/").databaseValue,
                (scope.path + "0").databaseValue,
            ]
        )
    }

    static func fetchSQL(filter: AssetFilter, names: Bool) -> (sql: String, arguments: [DatabaseValue]) {
        (
            """
            SELECT f.id, f.asset_id, f.size, f.modified_ns, a.kind, a.width, a.height, a.orientation, a.rotation,
                a.capture_date_ms, a.duration_seconds, a.dominant_color, f.volume_id, a.is_favorite\(names ? ", f.name" : "")
            FROM file_instances f JOIN assets a ON a.id = f.asset_id
            WHERE \(filter.sql)
            """,
            filter.arguments
        )
    }

    /// Reads by column index, because this runs once per row of the folder.
    mutating func append(_ row: Row, names: Bool, sort: SortKey) {
        let kind: Int = row[4]
        let duration: Double? = row[10]
        let color: Int64? = row[11]
        var rowFlags: BrowseResult.Flags = kind == MediaKind.video.rawValue ? .video : []
        if color != nil { rowFlags.insert(.hasColor) }
        if row[13] as Bool { rowFlags.insert(.favorite) }

        instances.append(row[0])
        assets.append(row[1])
        volumes.append(row[12])
        aspects.append(Self.aspect(
            width: row[5], height: row[6], orientation: row[7], rotation: row[8], isVideo: rowFlags.contains(.video)))
        colors.append(UInt32(truncatingIfNeeded: color ?? 0))
        flags.append(rowFlags)
        durations.append(Float(duration ?? 0))
        let rotation: Int = row[8]
        rotations.append(UInt8(truncatingIfNeeded: rotation & 3))
        if rotation != 0 { hasRotations = true }

        switch sort {
        case .date:
            let capture: Int64? = row[9]
            let modified: Int64 = row[3]
            numericKeys.append(capture ?? modified / 1_000_000)
        case .size:
            numericKeys.append(row[2])
        case .duration:
            numericKeys.append(duration.map { Int64($0 * 1000) } ?? -1)
        case .name, .type:
            let name: String = row[14]
            textOffsets.append(Int32(textKeys.count))
            if sort == .type {
                let fileExtension = RelativePath(directory: "", name: name).fileExtension.lowercased()
                textKeys.append(contentsOf: fileExtension.utf8)
                textKeys.append(1)  // Sorts below every character, so a shorter extension comes first.
            }
            NaturalSortKey.append(name, to: &textKeys)
        }
    }

    static func aspect(width: Int?, height: Int?, orientation: Int?, rotation: Int, isVideo: Bool) -> Float {
        guard let width, let height, width > 0, height > 0 else { return isVideo ? defaultVideoAspect : 1 }
        // EXIF orientations 5 to 8 are a quarter turn, and so is an odd non-destructive rotation.
        let turned = ((orientation ?? 1) >= 5) != (rotation % 2 == 1)
        let aspect = turned ? Float(height) / Float(width) : Float(width) / Float(height)
        return min(max(aspect, aspectRange.lowerBound), aspectRange.upperBound)
    }

    func sorted(
        by sort: BrowseSort, preferring preferred: Set<VolumeID> = [], holding held: BrowseResult? = nil
    ) -> BrowseResult {
        var order = uniqueRows(preferring: preferred)
        var flags = flags
        if let stacks { order = stacks.collapse(order, assets: assets, flags: &flags) }
        if let held { hold(&order, as: held) } else { self.sort(&order, by: sort) }
        return BrowseResult(
            assetIDs: order.map { assets[Int($0)] },
            instanceIDs: order.map { instances[Int($0)] },
            aspects: order.map { aspects[Int($0)] },
            colors: order.map { colors[Int($0)] },
            flags: order.map { flags[Int($0)] },
            durations: order.map { durations[Int($0)] },
            // Most libraries turn nothing, so their results carry no rotations at all.
            rotations: hasRotations ? order.map { rotations[Int($0)] } : [])
    }

    /// Puts rows in the order `held` has them, then new ones as they were added.
    private func hold(_ order: inout [Int32], as held: BrowseResult) {
        var positions = [Int64: Int64](minimumCapacity: held.count)
        for (position, asset) in held.assetIDs.enumerated() { positions[asset] = Int64(position) }
        // Instance IDs start at 1, so every new row sorts after every held one.
        let keys = assets.indices.map { positions[assets[$0]] ?? Int64(held.count) + instances[$0] }
        order.sort { keys[Int($0)] < keys[Int($1)] }
    }

    private func sort(_ order: inout [Int32], by sort: BrowseSort) {
        switch sort.key {
        case .date, .size, .duration:
            numericKeys.withUnsafeBufferPointer { keys in
                order.sort { keys[Int($0)] != keys[Int($1)] ? keys[Int($0)] < keys[Int($1)] : $0 < $1 }
            }
        case .name, .type:
            textKeys.withUnsafeBufferPointer { bytes in
                textOffsets.withUnsafeBufferPointer { offsets in
                    let base = bytes.baseAddress!
                    order.sort { left, right in
                        let a = base + Int(offsets[Int(left)])
                        let b = base + Int(offsets[Int(right)])
                        var index = 0
                        // Every key ends in its only zero byte.
                        while a[index] == b[index] {
                            if a[index] == 0 { return left < right }
                            index += 1
                        }
                        return a[index] < b[index]
                    }
                }
            }
        }
        if !sort.ascending { order.reverse() }
        if sort.key == .duration {
            // Items with no duration go last, in both directions.
            let timed = order.filter { numericKeys[Int($0)] >= 0 }
            let untimed = order.filter { numericKeys[Int($0)] < 0 }
            order = timed + untimed
        }
    }

    /// Rows to keep: one for each asset, the first on a preferred volume if any, else the first. A bitmap
    /// over the id range is much cheaper than a set, and ids are dense.
    private func uniqueRows(preferring preferred: Set<VolumeID>) -> [Int32] {
        guard let lowest = assets.min(), let highest = assets.max() else { return [] }
        let range = Int(highest - lowest) + 1
        var seen = [UInt64](repeating: 0, count: range / 64 + 1)
        var rows: [Int32] = []
        rows.reserveCapacity(assets.count)
        let preferredIDs = Set(preferred.map(\.rawValue))
        let distinctVolumes = Set(volumes)
        // One volume, or none preferred among them, needs only one pass. That's every folder.
        let passes = distinctVolumes.count > 1 && !preferredIDs.isDisjoint(with: distinctVolumes) ? 2 : 1
        for pass in 0..<passes {
            for (row, asset) in assets.enumerated() {
                if passes == 2, (pass == 0) != preferredIDs.contains(volumes[row]) { continue }
                let bit = Int(asset - lowest)
                let mask: UInt64 = 1 << UInt64(bit & 63)
                if seen[bit >> 6] & mask == 0 {
                    seen[bit >> 6] |= mask
                    rows.append(Int32(row))
                }
            }
        }
        // The second pass appended out of order, and ties sort by row.
        if passes == 2 { rows.sort() }
        return rows
    }
}

/// Which assets cover which, for collapsing stacks. Bounded by the number of stacked assets.
///
/// Two layers: a pair's cover hides its RAW or movie, and a scene's cover hides the rest of the scene,
/// pair covers included. A RAW whose JPEG is hidden in a scene stays hidden, because its own cover is
/// still in the result.
struct StackMap: Sendable {
    /// Member asset to its pair's cover. Covers aren't here.
    var pairCoverOf: [Int64: Int64] = [:]
    /// Member asset to its scene's cover.
    var sceneCoverOf: [Int64: Int64] = [:]
    /// Cover asset to the flags its tile shows.
    var flagsOf: [Int64: BrowseResult.Flags] = [:]
    /// Covers whose stacks are open, so their members show.
    var open: Set<Int64> = []

    static func fetch(_ db: Database, open: Set<Int64> = [], scenes: Bool = true) throws -> StackMap {
        var map = StackMap()
        map.open = open
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT s.kind, s.cover_asset_id, m.asset_id FROM stacks s JOIN stack_members m ON m.stack_id = s.id
                WHERE s.cover_asset_id IS NOT NULL
                """)
        while let row = try rows.next() {
            guard let kind = StackKind(rawValue: row[0]), scenes || !kind.isScene else { continue }
            let cover: Int64 = row[1]
            let member: Int64 = row[2]
            if member == cover {
                map.flagsOf[cover, default: []].insert(flag(kind))
            } else if kind.isScene {
                map.sceneCoverOf[member] = cover
            } else {
                map.pairCoverOf[member] = cover
            }
        }
        return map
    }

    static func flag(_ kind: StackKind) -> BrowseResult.Flags {
        switch kind {
        case .livePhoto: .livePhoto
        case .rawAndJPEG: .rawPair
        case .similarScene: .similarScenes
        case .nearDuplicate: .nearDuplicates
        }
    }

    /// Drops members whose cover is in the same result, unless the cover's stack is open, and marks
    /// those covers. A member whose cover isn't here stays, so a favorite RAW still shows in Favorites
    /// without its JPEG.
    func collapse(_ order: [Int32], assets: [Int64], flags: inout [BrowseResult.Flags]) -> [Int32] {
        guard !flagsOf.isEmpty else { return order }
        var present = Set<Int64>()
        present.reserveCapacity(flagsOf.count)
        for row in order where flagsOf[assets[Int(row)]] != nil { present.insert(assets[Int(row)]) }
        guard !present.isEmpty else { return order }
        func hides(_ cover: Int64?) -> Bool {
            guard let cover else { return false }
            return present.contains(cover) && !open.contains(cover)
        }
        var kept: [Int32] = []
        kept.reserveCapacity(order.count)
        for row in order {
            let asset = assets[Int(row)]
            if hides(pairCoverOf[asset]) || hides(sceneCoverOf[asset]) { continue }
            if let marks = flagsOf[asset] {
                flags[Int(row)].formUnion(marks)
                if open.contains(asset) { flags[Int(row)].insert(.openStack) }
            }
            kept.append(row)
        }
        return kept
    }
}
