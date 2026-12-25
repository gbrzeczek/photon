import Foundation
internal import GRDB

/// What thumbnails take on the internal disk, by size.
public struct ThumbnailUsage: Hashable, Sendable {
    /// Small thumbnails, and embedded previews still waiting for one.
    public var small: Int64
    public var large: Int64
    public var total: Int64 { small + large }

    public init(small: Int64 = 0, large: Int64 = 0) {
        self.small = small
        self.large = large
    }

    static func += (left: inout Self, right: Self) {
        left.small += right.small
        left.large += right.large
    }
}

/// A drive or a folder, and what removing its thumbnails would free. A photo that also has a copy
/// somewhere else counts at the nearest folder holding every copy, because its thumbnails stay until
/// all of them are included.
public struct FolderUsage: Hashable, Sendable, Identifiable {
    /// An empty path is the whole drive.
    public var scope: BrowseScope
    /// A folder the user added, which can be removed from the library.
    public var isRoot: Bool
    public var usage: ThumbnailUsage
    /// Largest first, and only those with something stored.
    public var children: [FolderUsage]
    public var id: BrowseScope { scope }

    public init(scope: BrowseScope, isRoot: Bool, usage: ThumbnailUsage, children: [FolderUsage]) {
        self.scope = scope
        self.isRoot = isRoot
        self.usage = usage
        self.children = children
    }
}

public struct StorageUsage: Hashable, Sendable {
    /// Every volume in the library, connected or not, hidden or not. Largest first.
    public var volumes: [FolderUsage] = []
    /// Thumbnails of photos with copies on several volumes.
    public var shared = ThumbnailUsage()
    /// Everything stored, thumbnails of kept favorites with no file included.
    public var total = ThumbnailUsage()
}

/// What `removeFromLibrary` did.
public struct LibraryRemoval: Hashable, Sendable {
    public var files = 0
    /// The volume has no folders left, so it went too.
    public var removedVolume = false
    public init() {}
}

/// Where a thumbnail's bytes were copied to.
public struct ThumbnailMove: Sendable {
    public var assetID: AssetID
    public var from: ThumbnailLocation
    public var to: ThumbnailLocation

    public init(assetID: AssetID, from: ThumbnailLocation, to: ThumbnailLocation) {
        self.assetID = assetID
        self.from = from
        self.to = to
    }
}

extension LibraryStore {
    // MARK: Usage

    /// What thumbnails take, by volume and folder. Run it off the main thread: the cost grows with the
    /// library.
    public func storageUsage() async throws -> StorageUsage {
        try await pool.read { db in
            let sizes = """
                SELECT asset_id, sum(CASE WHEN tier = 2 THEN 0 ELSE byte_count END) AS small,
                    sum(CASE WHEN tier = 2 THEN byte_count ELSE 0 END) AS large
                FROM thumbnails GROUP BY asset_id
                """
            var folders: [BrowseScope: ThumbnailUsage] = [:]
            // Nearly every asset has one file, so SQLite adds those up by folder.
            let single = try Row.fetchCursor(
                db,
                sql: """
                    SELECT f.volume_id, f.directory, sum(t.small), sum(t.large) FROM (\(sizes)) t
                    JOIN (
                        SELECT asset_id, min(volume_id) AS volume_id, min(directory) AS directory
                        FROM file_instances GROUP BY asset_id HAVING count(*) = 1
                    ) f ON f.asset_id = t.asset_id
                    GROUP BY f.volume_id, f.directory
                    """)
            while let row = try single.next() {
                folders[BrowseScope(volume: VolumeID(rawValue: row[0]), path: row[1]), default: ThumbnailUsage()]
                    += ThumbnailUsage(small: row[2], large: row[3])
            }

            var usage = StorageUsage()
            var current: (asset: Int64, scope: BrowseScope?, usage: ThumbnailUsage)?
            func finish() {
                guard let current else { return }
                if let scope = current.scope {
                    folders[scope, default: ThumbnailUsage()] += current.usage
                } else {
                    usage.shared += current.usage
                }
            }
            let copies = try Row.fetchCursor(
                db,
                sql: """
                    SELECT f.asset_id, f.volume_id, f.directory, t.small, t.large FROM (\(sizes)) t
                    JOIN file_instances f ON f.asset_id = t.asset_id
                    WHERE t.asset_id IN (SELECT asset_id FROM file_instances GROUP BY asset_id HAVING count(*) > 1)
                    ORDER BY f.asset_id
                    """)
            while let row = try copies.next() {
                let asset: Int64 = row[0]
                let scope = BrowseScope(volume: VolumeID(rawValue: row[1]), path: row[2])
                if current?.asset == asset {
                    let nearest = current?.scope.flatMap { Self.nearestFolder(holding: $0, and: scope) }
                    current?.scope = nearest
                } else {
                    finish()
                    current = (asset, scope, ThumbnailUsage(small: row[3], large: row[4]))
                }
            }
            finish()

            if let row = try Row.fetchOne(db, sql: "SELECT coalesce(sum(small), 0), coalesce(sum(large), 0) FROM (\(sizes))") {
                usage.total = ThumbnailUsage(small: row[0], large: row[1])
            }
            let volumes = try Int64.fetchAll(db, sql: "SELECT id FROM volumes ORDER BY id").map(VolumeID.init(rawValue:))
            let roots = try Row.fetchAll(db, sql: "SELECT * FROM library_roots").map { $0.libraryRoot() }
            let byVolume = Dictionary(grouping: folders, by: \.key.volume)
            usage.volumes = volumes.map { volume in
                Self.usageTree(
                    volume: volume, roots: roots.filter { $0.volumeID == volume }.map(\.relativePath),
                    folders: byVolume[volume]?.map { ($0.key.path, $0.value) } ?? [])
            }.sorted(by: Self.isLarger)
            return usage
        }
    }

    /// Nil when they're on different volumes.
    private static func nearestFolder(holding a: BrowseScope, and b: BrowseScope) -> BrowseScope? {
        guard a.volume == b.volume else { return nil }
        if a.path == b.path { return a }
        let shared = zip(a.path.split(separator: "/"), b.path.split(separator: "/")).prefix { $0 == $1 }.map(\.0)
        return BrowseScope(volume: a.volume, path: shared.joined(separator: "/"))
    }

    private static func isLarger(_ a: FolderUsage, _ b: FolderUsage) -> Bool {
        (b.usage.total, a.scope.path) < (a.usage.total, b.scope.path)
    }

    /// The volume, the folders added on it, and the folders inside those. Folders above an added one, such
    /// as `Users` on the internal disk, are left out.
    private static func usageTree(
        volume: VolumeID, roots: [String], folders: [(path: String, usage: ThumbnailUsage)]
    ) -> FolderUsage {
        var totals: [String: ThumbnailUsage] = [:]
        var children: [String: Set<String>] = [:]
        for (path, usage) in folders {
            var path = path
            totals[path, default: ThumbnailUsage()] += usage
            while !path.isEmpty {
                let parent = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
                children[parent, default: []].insert(path)
                totals[parent, default: ThumbnailUsage()] += usage
                path = parent
            }
        }
        func node(_ path: String) -> FolderUsage {
            FolderUsage(
                scope: BrowseScope(volume: volume, path: path), isRoot: roots.contains(path),
                usage: totals[path] ?? ThumbnailUsage(),
                children: (children[path] ?? []).map(node).filter { $0.usage.total > 0 }.sorted(by: isLarger))
        }
        if roots.contains("") { return node("") }
        // A folder added inside another added folder is already in its tree.
        let outermost = roots.filter { root in !roots.contains { $0 != root && root.hasPrefix($0 + "/") } }
        return FolderUsage(
            scope: BrowseScope(volume: volume, path: ""), isRoot: false, usage: totals[""] ?? ThumbnailUsage(),
            children: outermost.map(node).sorted(by: isLarger))
    }

    /// The database's own size, with the changes waiting beside it.
    public func databaseByteCount() async -> Int64 {
        let path = databaseURL.path
        return await Task.detached(priority: .utility) {
            [path, path + "-wal"].reduce(0) { total, path in
                let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64
                return total + (size ?? 0)
            }
        }.value
    }

    // MARK: Removing thumbnails

    /// Forgets the thumbnails of photos whose every file is in `scope`, or of the whole library for nil.
    /// A finished asset stays finished, so the background stage doesn't make them all again: a tile that
    /// needs one asks for it. The bytes stay in their packs until those are compacted.
    /// Returns how many thumbnails went.
    @discardableResult
    public func removeThumbnails(in scope: BrowseScope?, tiers: Set<ThumbnailTier>) async throws -> Int {
        guard !tiers.isEmpty else { return 0 }
        return try await pool.write { db in
            var sql = "DELETE FROM thumbnails WHERE tier IN (\(databaseQuestionMarks(count: tiers.count)))"
            var arguments = tiers.map(\.rawValue.databaseValue)
            if let scope {
                let filter = BrowseColumns.filter(scope, alias: "f")
                sql += """
                     AND asset_id IN (SELECT f.asset_id FROM file_instances f WHERE \(filter.sql))
                     AND NOT EXISTS (
                        SELECT 1 FROM file_instances f WHERE f.asset_id = thumbnails.asset_id AND NOT (\(filter.sql)))
                    """
                arguments += filter.arguments + filter.arguments
            }
            try db.execute(sql: sql, arguments: StatementArguments(arguments))
            return db.changesCount
        }
    }

    // MARK: Removing from the library

    /// Takes a drive (an empty path) or an added folder out of the library. Nothing on the drive is
    /// touched, so this works offline.
    ///
    /// Assets with a favorite, album, tag or rotation stay without files, as after Move to Trash, and
    /// reattach by hash if the drive is added again. Files another added folder also covers stay.
    public func removeFromLibrary(_ scope: BrowseScope) async throws -> LibraryRemoval {
        try await pool.write { db in
            var removal = LibraryRemoval()
            let roots = try Row.fetchAll(
                db, sql: "SELECT * FROM library_roots WHERE volume_id = ?", arguments: [scope.volume.rawValue]
            ).map { $0.libraryRoot() }
            let remaining = scope.path.isEmpty ? [] : roots.filter { $0.relativePath != scope.path }
            guard scope.path.isEmpty || remaining.count < roots.count else { throw LibraryError.notFound }
            removal.removedVolume = remaining.isEmpty

            try db.execute(
                sql: "DELETE FROM library_roots WHERE volume_id = ? AND relative_path = ?",
                arguments: [scope.volume.rawValue, scope.path])
            let kept = remaining.map { BrowseScope(volume: scope.volume, path: $0.relativePath) }
            if kept.contains(where: { $0.contains(scope) }) { return removal }

            // The last folder takes the whole volume with it.
            let target = removal.removedVolume ? BrowseScope(volume: scope.volume, path: "") : scope
            /// `target` without the folders that stay, over a table's folder column.
            func filter(_ column: String) -> (sql: String, arguments: StatementArguments) {
                func inside(_ scope: BrowseScope) -> (String, [DatabaseValue]) {
                    guard !scope.path.isEmpty else { return ("volume_id = ?", [scope.volume.rawValue.databaseValue]) }
                    return (
                        "(volume_id = ? AND (\(column) = ? OR (\(column) >= ? AND \(column) < ?)))",
                        [
                            scope.volume.rawValue.databaseValue, scope.path.databaseValue,
                            (scope.path + "/").databaseValue, (scope.path + "0").databaseValue,
                        ])
                }
                var (sql, arguments) = inside(target)
                for scope in kept where target.contains(scope) {
                    let (inner, values) = inside(scope)
                    sql += " AND NOT \(inner)"
                    arguments += values
                }
                return (sql, StatementArguments(arguments))
            }

            try db.execute(sql: "CREATE TEMP TABLE IF NOT EXISTS removed_assets (id INTEGER PRIMARY KEY)")
            try db.execute(sql: "DELETE FROM removed_assets")
            let files = filter("directory")
            try db.execute(
                sql: "INSERT OR IGNORE INTO removed_assets SELECT asset_id FROM file_instances WHERE \(files.sql)",
                arguments: files.arguments)
            try db.execute(sql: "DELETE FROM file_instances WHERE \(files.sql)", arguments: files.arguments)
            removal.files = db.changesCount
            // From here on, only assets with no file left anywhere.
            try db.execute(sql: "DELETE FROM removed_assets WHERE id IN (SELECT asset_id FROM file_instances)")

            let views = filter("relative_path")
            for table in ["sessions", "expanded_folders", "hidden_folders"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE \(views.sql)", arguments: views.arguments)
            }
            // A place in All Items or an album isn't a reason to keep a photo.
            for column in ["anchor_asset_id", "current_asset_id"] {
                try db.execute(
                    sql: "UPDATE sessions SET \(column) = NULL WHERE \(column) IN (SELECT id FROM removed_assets)")
            }
            // A pair is found by name in one folder, so it means nothing once a member is gone.
            try db.execute(
                sql: """
                    DELETE FROM stacks WHERE kind IN (1, 2) AND id IN (
                        SELECT stack_id FROM stack_members WHERE asset_id IN (SELECT id FROM removed_assets))
                    """)
            try db.execute(
                sql: "DELETE FROM assets WHERE id IN (SELECT id FROM removed_assets) AND \(Self.isUnreferencedSQL)")
            // What's kept for its favorite, album or tag shows nowhere, so its pictures can go. They're
            // made again if its file comes back.
            try db.execute(sql: "DELETE FROM thumbnails WHERE asset_id IN (SELECT id FROM removed_assets)")
            try db.execute(
                sql: "UPDATE assets SET thumbnail_state = 0 WHERE id IN (SELECT id FROM removed_assets)")
            try db.execute(sql: "DELETE FROM removed_assets")
            if removal.removedVolume {
                try db.execute(sql: "DELETE FROM volumes WHERE id = ?", arguments: [scope.volume.rawValue])
            }
            return removal
        }
    }

    /// Gives the database's unused pages back to the disk, if they're a fifth of it or more. Other writes
    /// wait for it, and reads don't.
    public func reclaimDatabaseSpace() async throws {
        try await pool.writeWithoutTransaction { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let unused = try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
            guard unused > 256, unused * 5 >= pages else { return }
            try db.execute(sql: "VACUUM")
            // The rebuilt database went through the log, which would otherwise keep that size.
            _ = try Row.fetchAll(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    // MARK: Compaction

    /// Packs where at least an eighth of the bytes belong to nothing. Least left to copy first, so that
    /// a full disk gets room before anything big is copied.
    public func sparseThumbnailPacks() async throws -> [Int64] {
        try await pool.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    SELECT p.id FROM thumbnail_packs p
                    LEFT JOIN (SELECT pack_id, sum(byte_count) AS live FROM thumbnails GROUP BY pack_id) t
                        ON t.pack_id = p.id
                    WHERE p.byte_count > 0 AND (p.byte_count - coalesce(t.live, 0)) * 8 >= p.byte_count
                    ORDER BY coalesce(t.live, 0), p.id
                    """)
        }
    }

    /// Up to `limit` thumbnails in a pack from `offset` on, in the order they're stored.
    public func thumbnails(
        inPack pack: Int64, from offset: Int64, limit: Int
    ) async throws -> [(assetID: AssetID, location: ThumbnailLocation)] {
        try await pool.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM thumbnails WHERE pack_id = ? AND byte_offset >= ? ORDER BY byte_offset LIMIT ?",
                arguments: [pack, offset, limit]
            ).map { row in
                (
                    AssetID(rawValue: row["asset_id"]),
                    ThumbnailLocation(
                        tier: ThumbnailTier(rawValue: row["tier"]) ?? .small, packID: row["pack_id"],
                        offset: row["byte_offset"], length: row["byte_count"], width: row["width"],
                        height: row["height"])
                )
            }
        }
    }

    /// Points thumbnails at their copies, and forgets `lost` ones whose bytes can't be read. One replaced
    /// since it was copied keeps its new place. On disk when this returns, because the caller goes on to
    /// delete the old bytes, and a disconnected drive's can't be made again.
    public func moveThumbnails(
        _ moves: [ThumbnailMove], lost: [(assetID: AssetID, location: ThumbnailLocation)]
    ) async throws {
        try await pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA synchronous = FULL")
            defer { try? db.execute(sql: "PRAGMA synchronous = NORMAL") }
            try db.inTransaction {
                for move in moves {
                    try db.execute(
                        sql: """
                            UPDATE thumbnails SET pack_id = ?, byte_offset = ?
                            WHERE asset_id = ? AND tier = ? AND pack_id = ? AND byte_offset = ?
                            """,
                        arguments: [
                            move.to.packID, move.to.offset, move.assetID.rawValue, move.from.tier.rawValue,
                            move.from.packID, move.from.offset,
                        ])
                }
                for (asset, location) in lost { try Self.deleteThumbnail(of: asset, at: location, db) }
                return .commit
            }
        }
    }

    /// Returns whether it was still there.
    @discardableResult
    static func deleteThumbnail(of asset: AssetID, at location: ThumbnailLocation, _ db: Database) throws -> Bool {
        try db.execute(
            sql: "DELETE FROM thumbnails WHERE asset_id = ? AND tier = ? AND pack_id = ? AND byte_offset = ?",
            arguments: [asset.rawValue, location.tier.rawValue, location.packID, location.offset])
        return db.changesCount > 0
    }

    /// Removes a pack's row if nothing is stored there any more. The caller deletes the file.
    public func deleteThumbnailPackIfEmpty(_ id: Int64) async throws -> Bool {
        try await pool.write { db in
            try db.execute(
                sql: """
                    DELETE FROM thumbnail_packs
                    WHERE id = ? AND NOT EXISTS (SELECT 1 FROM thumbnails WHERE pack_id = thumbnail_packs.id)
                    """,
                arguments: [id])
            return db.changesCount > 0
        }
    }
}
