import Foundation

extension Store {
    /// Export from a copy without creating, upgrading or overwriting the input database.
    public static func exportSync(from database: URL, to destination: URL, deviceName: String) throws -> SyncSnapshot {
        let source = database.standardizedFileURL.resolvingSymlinksInPath()
        let output = destination.standardizedFileURL.resolvingSymlinksInPath()
        let info = try source.resourceValues(forKeys: [.isRegularFileKey, .fileResourceIdentifierKey])
        guard info.isRegularFile == true else { throw DatabaseError.invalidSource }
        let reserved = ["", "-wal", "-shm", "-journal"].map { source.path + $0 }
        guard !reserved.contains(where: { $0.caseInsensitiveCompare(output.path) == .orderedSame }) else {
            throw DatabaseError.conflictingDestination
        }
        if FileManager.default.fileExists(atPath: output.path) {
            let existing = try output.resourceValues(forKeys: [.isRegularFileKey, .fileResourceIdentifierKey])
            guard existing.isRegularFile == true, ["matinee", "json"].contains(output.pathExtension.lowercased()),
                  info.fileResourceIdentifier?.isEqual(existing.fileResourceIdentifier) != true else {
                throw DatabaseError.conflictingDestination
            }
        }

        let db = try SQLite(path: source.path, readOnlyCopy: true)
        let version = try db.query("PRAGMA user_version") { $0.int(0) ?? 0 }.first ?? 0
        guard version > 0 else { throw DatabaseError.invalidSource }
        guard version <= schemaVersion else { throw DatabaseError.newerSchema(version) }
        let snapshot: SyncSnapshot
        if version < schemaVersion {
            // Migrate only the private backup. A library may include large caches that needn't fit in RAM.
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let copy = try SQLite(path: folder.appending(path: "migration.sqlite").path)
            try db.backup(to: copy)
            try migrate(copy)
            snapshot = try copy.syncSnapshot(exportedAt: Date.now.timeIntervalSince1970, sourceDeviceName: deviceName)
        } else {
            snapshot = try db.transaction(readOnly: true) {
                try db.syncSnapshot(exportedAt: Date.now.timeIntervalSince1970, sourceDeviceName: deviceName)
            }
        }
        try snapshot.validate()
        let data = try snapshot.encode()
        guard data.count <= SyncSnapshot.maxFileBytes else {
            throw SyncFormatError.fileTooLarge(maxBytes: SyncSnapshot.maxFileBytes)
        }
        try data.write(to: output, options: .atomic)
        return snapshot
    }
}
