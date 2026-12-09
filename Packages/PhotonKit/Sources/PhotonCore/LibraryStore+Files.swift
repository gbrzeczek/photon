import Foundation
internal import GRDB

// What the file operations layer records once it has changed a file on disk. The file itself is changed
// in PhotonIndex, through the volume's scheduler. Only the library changes here.
extension LibraryStore {
    public func fileInstances(_ ids: [FileInstanceID]) async throws -> [FileInstance] {
        guard !ids.isEmpty else { return [] }
        return try await pool.read { db in
            let byID = Dictionary(
                try Row.fetchAll(
                    db, sql: "SELECT * FROM file_instances WHERE id IN (\(databaseQuestionMarks(count: ids.count)))",
                    arguments: StatementArguments(ids.map(\.rawValue))
                ).map { ($0["id"] as Int64, $0.fileInstance()) },
                uniquingKeysWith: { first, _ in first })
            return ids.compactMap { byID[$0.rawValue] }
        }
    }

    /// Photon renamed a file on disk. It keeps its row, and so its asset and everything attached to it.
    ///
    /// A rescan running meanwhile may already have listed the new name as a new file. That row is the
    /// same file, so it goes, along with its provisional asset if nothing else holds it. If the old row
    /// went too, the rescan has recorded the change already and nothing is done.
    public func recordRename(_ id: FileInstanceID, to name: String) async throws {
        try await pool.write { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT volume_id, directory, name FROM file_instances WHERE id = ?", arguments: [id.rawValue])
            else { return }
            let volume: Int64 = row["volume_id"]
            let directory: String = row["directory"]
            guard (row["name"] as String) != name else { return }
            if let clash = try Row.fetchOne(
                db, sql: "SELECT id, asset_id FROM file_instances WHERE volume_id = ? AND directory = ? AND name = ?",
                arguments: [volume, directory, name])
            {
                try db.execute(sql: "DELETE FROM file_instances WHERE id = ?", arguments: [clash["id"] as Int64])
                try Self.deleteAssetIfUnreferenced(clash["asset_id"], db)
            }
            try db.execute(sql: "UPDATE file_instances SET name = ? WHERE id = ?", arguments: [name, id.rawValue])
        }
    }

    /// Files Photon moved to the Trash. An asset keeps its row while anything refers to it, so a file put
    /// back from the Trash finds its favorite, albums and tags again once it's hashed.
    public func recordRemoval(_ ids: [FileInstanceID]) async throws {
        guard !ids.isEmpty else { return }
        try await pool.write { db in
            for id in ids {
                guard let asset = try Int64.fetchOne(
                    db, sql: "SELECT asset_id FROM file_instances WHERE id = ?", arguments: [id.rawValue])
                else { continue }
                try db.execute(sql: "DELETE FROM file_instances WHERE id = ?", arguments: [id.rawValue])
                try Self.deleteAssetIfUnreferenced(asset, db)
            }
        }
    }

    /// The other files of the RAW+JPEG or Live Photo pair holding this file's content, in the same folder.
    /// A pair is one picture, so renaming or trashing it takes them along.
    public func pairCompanions(of id: FileInstanceID) async throws -> [FileInstance] {
        try await pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT f2.* FROM file_instances f
                    JOIN stack_members m ON m.asset_id = f.asset_id
                    JOIN stacks s ON s.id = m.stack_id AND s.kind IN (1, 2)
                    JOIN stack_members m2 ON m2.stack_id = s.id AND m2.asset_id != f.asset_id
                    JOIN file_instances f2 ON f2.asset_id = m2.asset_id
                        AND f2.volume_id = f.volume_id AND f2.directory = f.directory
                    WHERE f.id = ?
                    ORDER BY f2.name
                    """,
                arguments: [id.rawValue]
            ).map { $0.fileInstance() }
        }
    }

    /// The movie of the Live Photo whose still is `still`, beside it in the same folder. Nil when the
    /// file isn't a Live Photo's still.
    public func livePhotoMotion(of still: FileInstanceID) async throws -> FileInstance? {
        try await pool.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT f2.* FROM file_instances f
                    JOIN stacks s ON s.cover_asset_id = f.asset_id AND s.kind = 2
                    JOIN stack_members m ON m.stack_id = s.id AND m.asset_id != f.asset_id
                    JOIN assets a ON a.id = m.asset_id AND a.kind = 2
                    JOIN file_instances f2 ON f2.asset_id = m.asset_id
                        AND f2.volume_id = f.volume_id AND f2.directory = f.directory
                    WHERE f.id = ?
                    ORDER BY f2.name LIMIT 1
                    """,
                arguments: [still.rawValue]
            )?.fileInstance()
        }
    }
}
