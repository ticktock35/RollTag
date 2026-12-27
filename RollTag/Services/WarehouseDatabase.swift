import Foundation
import SQLite3

final class WarehouseDatabase {
    private var db: OpaquePointer?
    /// Guards `db` so `close()` (eject) cannot race a scan or analysis statement on another thread.
    private let lock = NSRecursiveLock()
    let rootURL: URL
    let warehouseID: UUID

    var databaseURL: URL {
        rootURL
            .appendingPathComponent(MediaConstants.rolltagDirectory)
            .appendingPathComponent(MediaConstants.databaseName)
    }

    var thumbsURL: URL {
        rootURL
            .appendingPathComponent(MediaConstants.rolltagDirectory)
            .appendingPathComponent(MediaConstants.thumbsDirectory)
    }

    init(rootURL: URL, warehouseID: UUID) throws {
        self.rootURL = rootURL
        self.warehouseID = warehouseID
        let fm = FileManager.default
        try fm.createDirectory(at: thumbsURL, withIntermediateDirectories: true)
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &db, flags, nil) != SQLITE_OK {
            throw WarehouseDBError.openFailed(String(cString: sqlite3_errmsg(db)))
        }
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA journal_mode = WAL;")
        try migrate()
    }

    deinit {
        close()
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return db == nil
    }

    /// The file this has open is no longer the one at its path: the folder was moved, deleted or replaced. SQLite itself
    /// would go on writing to it wherever it is now.
    var hasMoved: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return false }
        var moved: Int32 = 0
        // macOS answers SQLITE_IOERR_VNODE instead once the file is deleted.
        return sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) != SQLITE_OK || moved != 0
    }

    /// Folds the WAL back into warehouse.sqlite and closes the file, so the volume can be ejected.
    /// Later calls throw `WarehouseDBError.closed`.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return }
        sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        var statement = sqlite3_next_stmt(handle, nil)
        while let current = statement {
            statement = sqlite3_next_stmt(handle, current)
            sqlite3_finalize(current)
        }
        sqlite3_close_v2(handle)
        db = nil
    }

    func allFootage() throws -> [Footage] {
        let sql = """
        SELECT id, relative_path, filename, size, mtime, content_hash, phash, status,
               duration, width, height, created_at, updated_at, parent_id, user_notes, metadata_json
        FROM footage
        ORDER BY filename COLLATE NOCASE;
        """
        let rows = try query(sql)
        let tags = try allTags()
        let descriptions = try descriptions()
        return rows.map { row in
            let id = UUID(uuidString: row["id"] ?? "") ?? UUID()
            let capture = decodeCapture(row["metadata_json"]).sanitized()
            return Footage(
                id: id,
                warehouseID: warehouseID,
                relativePath: row["relative_path"] ?? "",
                filename: row["filename"] ?? "",
                size: Int64(row["size"] ?? "0") ?? 0,
                mtime: Int64(row["mtime"] ?? "0") ?? 0,
                contentHash: row["content_hash"].flatMap { $0.isEmpty ? nil : $0 },
                phash: row["phash"].flatMap { $0.isEmpty ? nil : $0 },
                status: FootageStatus(rawValue: row["status"] ?? "available") ?? .available,
                duration: row["duration"].flatMap(Double.init),
                width: row["width"].flatMap(Int.init),
                height: row["height"].flatMap(Int.init),
                createdAt: Date(timeIntervalSince1970: Double(row["created_at"] ?? "0") ?? 0),
                updatedAt: Date(timeIntervalSince1970: Double(row["updated_at"] ?? "0") ?? 0),
                parentID: row["parent_id"].flatMap(UUID.init(uuidString:)),
                userNotes: row["user_notes"] ?? "",
                tags: tags[id] ?? [],
                capturedAt: capture.capturedAt,
                capturedAtLocal: capture.capturedAtLocal,
                capturedAtHasTimeZone: capture.capturedAtHasTimeZone,
                capturedAtSource: capture.capturedAtSource,
                latitude: capture.latitude,
                longitude: capture.longitude,
                altitude: capture.altitude,
                gpsSource: capture.gpsSource,
                aiDescription: descriptions[id]
            )
        }
    }

    /// One transaction: a process killed half way leaves the previous state, not a half-written batch.
    /// The records are as old as the scan is long, so of a known item only what a scan finds out is written: its tags,
    /// notes, place and time may have been changed since.
    func apply(outcome: ReconcileOutcome) throws {
        try inTransaction {
            let existing = try Set(allFootage().map(\.id))
            for record in outcome.records {
                if existing.contains(record.id) {
                    try updateFile(record)
                } else {
                    try insert(record)
                }
            }
            try refreshDuplicateGroups(hashes: outcome.duplicateHashes)
        }
        let keep = Set(outcome.records.filter { $0.status == .available }.map(\.id))
        ThumbnailService.sweepOrphanThumbnails(in: thumbsURL, keep: keep)
        AudioWaveformCache.sweepOrphans(warehouseRoot: rootURL, keep: keep)
    }

    func insert(_ snapshot: FootageSnapshot) throws {
        let now = Date().timeIntervalSince1970
        try execute(
            """
            INSERT INTO footage (
                id, relative_path, filename, size, mtime, content_hash, phash, status,
                duration, width, height, created_at, updated_at, parent_id, user_notes, metadata_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            params: [
                snapshot.id.uuidString,
                snapshot.relativePath,
                snapshot.filename,
                snapshot.size,
                snapshot.mtime,
                snapshot.contentHash as Any,
                snapshot.phash as Any,
                snapshot.status.rawValue,
                snapshot.duration as Any,
                snapshot.width as Any,
                snapshot.height as Any,
                now,
                now,
                snapshot.parentID?.uuidString as Any,
                snapshot.userNotes,
                encodeMetadata(snapshot.captureMetadata)
            ]
        )
        try replaceTags(footageID: snapshot.id, tags: snapshot.tags)
    }

    func update(_ snapshot: FootageSnapshot) throws {
        try execute(
            """
            UPDATE footage SET
                relative_path = ?, filename = ?, size = ?, mtime = ?, content_hash = ?, phash = ?,
                status = ?, duration = ?, width = ?, height = ?, updated_at = ?, parent_id = ?,
                user_notes = ?, metadata_json = ?
            WHERE id = ?;
            """,
            params: [
                snapshot.relativePath,
                snapshot.filename,
                snapshot.size,
                snapshot.mtime,
                snapshot.contentHash as Any,
                snapshot.phash as Any,
                snapshot.status.rawValue,
                snapshot.duration as Any,
                snapshot.width as Any,
                snapshot.height as Any,
                Date().timeIntervalSince1970,
                snapshot.parentID?.uuidString as Any,
                snapshot.userNotes,
                encodeMetadata(snapshot.captureMetadata),
                snapshot.id.uuidString
            ]
        )
        try replaceTags(footageID: snapshot.id, tags: snapshot.tags)
    }

    /// Only what the file on disk says. Different contents make the picture hash void.
    func updateFile(_ snapshot: FootageSnapshot) throws {
        try execute(
            """
            UPDATE footage SET
                relative_path = ?, filename = ?, size = ?, mtime = ?, content_hash = ?, status = ?,
                phash = CASE WHEN ? THEN NULL ELSE phash END, updated_at = ?
            WHERE id = ?;
            """,
            params: [
                snapshot.relativePath,
                snapshot.filename,
                snapshot.size,
                snapshot.mtime,
                snapshot.contentHash as Any,
                snapshot.status.rawValue,
                snapshot.needsReanalysis ? 1 : 0,
                Date().timeIntervalSince1970,
                snapshot.id.uuidString
            ]
        )
    }

    func updateNotes(id: UUID, notes: String) throws {
        try execute("UPDATE footage SET user_notes = ?, updated_at = ? WHERE id = ?;", params: [notes, Date().timeIntervalSince1970, id.uuidString])
    }

    func updateAnalysis(id: UUID, phash: String?, duration: Double?, width: Int?, height: Int?) throws {
        try execute(
            "UPDATE footage SET phash = ?, duration = ?, width = ?, height = ?, updated_at = ? WHERE id = ?;",
            params: [
                phash as Any,
                duration as Any,
                width as Any,
                height as Any,
                Date().timeIntervalSince1970,
                id.uuidString
            ]
        )
    }

    /// 清掉 0,0 與行程亂猜寫入的座標。回傳被清掉的 footage id。
    func clearMisplacedGPS() throws -> [UUID] {
        let rows = try query("SELECT id, metadata_json FROM footage;")
        var cleared: [UUID] = []
        for row in rows {
            guard let id = UUID(uuidString: row["id"] ?? "") else { continue }
            let capture = decodeCapture(row["metadata_json"])
            guard capture.shouldResetMisplacedGPS else { continue }
            try updateCaptureMetadata(id: id, capture: capture.clearedGPS())
            cleared.append(id)
        }
        return cleared
    }

    func updateCaptureMetadata(id: UUID, capture: MediaMetadataSnapshot) throws {
        try execute(
            "UPDATE footage SET metadata_json = ?, updated_at = ? WHERE id = ?;",
            params: [
                encodeMetadata(capture) as Any,
                Date().timeIntervalSince1970,
                id.uuidString
            ]
        )
    }

    func addTags(_ tags: [TagAssignment], to ids: [UUID]) throws {
        for id in ids {
            for tag in TagAssignment.uniqued(tags) {
                try execute(
                    "DELETE FROM tags WHERE footage_id = ? AND category = ? AND value = ?;",
                    params: [id.uuidString, tag.category, tag.value]
                )
                try execute(
                    "INSERT INTO tags (footage_id, category, value, source) VALUES (?, ?, ?, ?);",
                    params: [id.uuidString, tag.category, tag.value, tag.source]
                )
            }
        }
    }

    func removeTags(_ tags: [TagAssignment], from ids: [UUID]) throws {
        for id in ids {
            for tag in tags {
                try execute(
                    "DELETE FROM tags WHERE footage_id = ? AND category = ? AND value = ?;",
                    params: [id.uuidString, tag.category, tag.value]
                )
            }
        }
    }

    func removeTags(source: String, from ids: [UUID]) throws {
        for id in ids {
            try execute(
                "DELETE FROM tags WHERE footage_id = ? AND source = ?;",
                params: [id.uuidString, source]
            )
        }
    }

    func duplicateGroups() throws -> [DuplicateGroup] {
        let groups = try query("SELECT id, content_hash, resolution FROM duplicate_groups;")
        let members = try query("SELECT group_id, footage_id FROM duplicate_members;")
        let grouped = Dictionary(grouping: members, by: { $0["group_id"] ?? "" })
        return groups.map { row in
            let idString = row["id"] ?? ""
            return DuplicateGroup(
                id: UUID(uuidString: idString) ?? UUID(),
                contentHash: row["content_hash"] ?? "",
                resolution: DuplicateResolution(rawValue: row["resolution"] ?? "unresolved") ?? .unresolved,
                memberIDs: (grouped[idString] ?? []).compactMap { $0["footage_id"].flatMap(UUID.init(uuidString:)) }
            )
        }
    }

    func removeFootage(id: UUID) throws {
        ThumbnailService.removeStoredThumbnail(at: thumbsURL.appendingPathComponent("\(id.uuidString).jpg"))
        AudioWaveformCache.remove(footageID: id, warehouseRoot: rootURL)
        try execute("DELETE FROM duplicate_members WHERE footage_id = ?;", params: [id.uuidString])
        try execute("DELETE FROM footage WHERE id = ?;", params: [id.uuidString])
    }

    func deleteDuplicateGroup(id: UUID) throws {
        try execute("DELETE FROM duplicate_groups WHERE id = ?;", params: [id.uuidString])
    }

    func setResolution(groupID: UUID, resolution: DuplicateResolution) throws {
        try execute(
            "UPDATE duplicate_groups SET resolution = ? WHERE id = ?;",
            params: [resolution.rawValue, groupID.uuidString]
        )
    }

    func mergeMetadata(keeperID: UUID, from others: [Footage], unionTags: Bool) throws {
        let keeperTags = try tags(for: keeperID)
        var next = Set(keeperTags)
        if unionTags {
            for item in others { next.formUnion(item.tags) }
        }
        try replaceTags(footageID: keeperID, tags: Array(next))
        if unionTags {
            for item in others {
                try replaceTags(footageID: item.id, tags: Array(next))
            }
        } else {
            for item in others {
                try replaceTags(footageID: item.id, tags: Array(next))
            }
        }
        if let notes = others.map(\.userNotes).first(where: { !$0.isEmpty }) {
            let current = try query("SELECT user_notes FROM footage WHERE id = ?;", params: [keeperID.uuidString]).first?["user_notes"] ?? ""
            if current.isEmpty {
                try updateNotes(id: keeperID, notes: notes)
            }
        }
    }

    func refreshDuplicateGroups(hashes: [String]) throws {
        let previous = try query("SELECT id, content_hash, resolution FROM duplicate_groups;")
        var previousByHash: [String: String] = [:]
        // Same content hash keeps its group id across rescans, so the duplicates selection and a pending
        // trash confirmation survive a rescan while the group still exists.
        var previousIDByHash: [String: UUID] = [:]
        for row in previous {
            if let hash = row["content_hash"], !hash.isEmpty {
                previousByHash[hash] = row["resolution"] ?? DuplicateResolution.unresolved.rawValue
                if previousIDByHash[hash] == nil, let id = row["id"].flatMap(UUID.init(uuidString:)) {
                    previousIDByHash[hash] = id
                }
            }
        }
        try execute("DELETE FROM duplicate_members;")
        try execute("DELETE FROM duplicate_groups;")
        let footage = try allFootage()
        let grouped = Dictionary(grouping: footage.filter { $0.status == .available && $0.contentHash != nil }) { $0.contentHash! }
        for (hash, items) in grouped where items.count > 1 {
            let groupID = previousIDByHash[hash] ?? UUID()
            try execute(
                "INSERT INTO duplicate_groups (id, content_hash, resolution) VALUES (?, ?, ?);",
                params: [groupID.uuidString, hash, previousByHash[hash] ?? DuplicateResolution.unresolved.rawValue]
            )
            for item in items {
                try execute(
                    "INSERT INTO duplicate_members (group_id, footage_id) VALUES (?, ?);",
                    params: [groupID.uuidString, item.id.uuidString]
                )
            }
        }
        _ = hashes
    }

    private func migrate() throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS schema_info (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS footage (
            id TEXT PRIMARY KEY,
            relative_path TEXT NOT NULL UNIQUE,
            filename TEXT NOT NULL,
            size INTEGER NOT NULL,
            mtime INTEGER NOT NULL,
            content_hash TEXT,
            phash TEXT,
            status TEXT NOT NULL,
            duration REAL,
            width INTEGER,
            height INTEGER,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            parent_id TEXT,
            user_notes TEXT,
            embedding_id TEXT,
            ai_tags_json TEXT,
            moved_from TEXT,
            davinci_id TEXT,
            metadata_json TEXT
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS tags (
            footage_id TEXT NOT NULL,
            category TEXT NOT NULL,
            value TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'user',
            PRIMARY KEY (footage_id, category, value, source),
            FOREIGN KEY (footage_id) REFERENCES footage(id) ON DELETE CASCADE
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS duplicate_groups (
            id TEXT PRIMARY KEY,
            content_hash TEXT NOT NULL,
            resolution TEXT NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS duplicate_members (
            group_id TEXT NOT NULL,
            footage_id TEXT NOT NULL,
            PRIMARY KEY (group_id, footage_id),
            FOREIGN KEY (group_id) REFERENCES duplicate_groups(id) ON DELETE CASCADE
        );
        """)
        // Tables of their own, so a version of RollTag that does not know them opens the database as before.
        try execute("""
        CREATE TABLE IF NOT EXISTS ai_descriptions (
            footage_id TEXT PRIMARY KEY,
            caption_zh TEXT NOT NULL,
            caption_en TEXT NOT NULL,
            model TEXT NOT NULL,
            prompt_version INTEGER NOT NULL,
            created_at REAL NOT NULL,
            batch_id TEXT NOT NULL,
            FOREIGN KEY (footage_id) REFERENCES footage(id) ON DELETE CASCADE
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS ai_batches (
            id TEXT PRIMARY KEY,
            model TEXT NOT NULL,
            created_at REAL NOT NULL,
            undone_at REAL
        );
        """)
        // One row per item of a batch, with the description it had before (NULL: none).
        try execute("""
        CREATE TABLE IF NOT EXISTS ai_batch_items (
            batch_id TEXT NOT NULL,
            footage_id TEXT NOT NULL,
            caption_zh TEXT,
            caption_en TEXT,
            model TEXT,
            prompt_version INTEGER,
            created_at REAL,
            previous_batch_id TEXT,
            PRIMARY KEY (batch_id, footage_id),
            FOREIGN KEY (batch_id) REFERENCES ai_batches(id) ON DELETE CASCADE,
            FOREIGN KEY (footage_id) REFERENCES footage(id) ON DELETE CASCADE
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS ai_batch_tags (
            batch_id TEXT NOT NULL,
            footage_id TEXT NOT NULL,
            change TEXT NOT NULL,
            category TEXT NOT NULL,
            value TEXT NOT NULL,
            source TEXT NOT NULL,
            PRIMARY KEY (batch_id, footage_id, change, category, value, source),
            FOREIGN KEY (batch_id) REFERENCES ai_batches(id) ON DELETE CASCADE,
            FOREIGN KEY (footage_id) REFERENCES footage(id) ON DELETE CASCADE
        );
        """)
        try execute("INSERT OR IGNORE INTO schema_info (key, value) VALUES ('version', '1');")
    }

    // MARK: - AI batches

    /// Puts the result for one item in place of its earlier AI tags, all of it or nothing, and notes what changed.
    /// Tags of the user's stay whatever the result says. `stale` are path tags that no longer hold. A result without a
    /// description takes the old one away: it told about the tags that are now replaced.
    func applyAIResult(
        _ tags: [TagAssignment],
        removing stale: [TagAssignment] = [],
        description: AIDescription? = nil,
        to id: UUID,
        batch: AIBatch
    ) throws {
        try inTransaction {
            let item = id.uuidString
            guard try !query("SELECT id FROM footage WHERE id = ?;", params: [item]).isEmpty else {
                throw WarehouseDBError.itemGone
            }
            let before = try storedTags(for: id)
            try execute("DELETE FROM tags WHERE footage_id = ? AND source = 'ai';", params: [item])
            for tag in stale where tag.source != "user" {
                try execute(
                    "DELETE FROM tags WHERE footage_id = ? AND category = ? AND value = ? AND source = ?;",
                    params: [item, tag.category, tag.value, tag.source]
                )
            }
            var present = try Set(storedTags(for: id).map(\.identityKey))
            for tag in TagAssignment.uniqued(tags) where present.insert(tag.identityKey).inserted {
                try insertTag(tag, for: id)
            }
            let after = try storedTags(for: id)

            try execute(
                "INSERT OR IGNORE INTO ai_batches (id, model, created_at) VALUES (?, ?, ?);",
                params: [batch.id.uuidString, batch.model, batch.createdAt]
            )
            try execute(
                """
                INSERT INTO ai_batch_items
                    (batch_id, footage_id, caption_zh, caption_en, model, prompt_version, created_at, previous_batch_id)
                SELECT ?, footage.id, caption_zh, caption_en, model, prompt_version, d.created_at, d.batch_id
                FROM footage LEFT JOIN ai_descriptions d ON d.footage_id = footage.id WHERE footage.id = ?;
                """,
                params: [batch.id.uuidString, item]
            )
            for (change, changed) in [("removed", before.subtracting(after)), ("added", after.subtracting(before))] {
                for tag in changed {
                    try execute(
                        """
                        INSERT INTO ai_batch_tags (batch_id, footage_id, change, category, value, source)
                        VALUES (?, ?, ?, ?, ?, ?);
                        """,
                        params: [batch.id.uuidString, item, change, tag.category, tag.value, tag.source]
                    )
                }
            }
            if let description {
                try execute(
                    """
                    INSERT OR REPLACE INTO ai_descriptions
                        (footage_id, caption_zh, caption_en, model, prompt_version, created_at, batch_id)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                    """,
                    params: [
                        item, description.zh, description.en, description.model, description.promptVersion,
                        description.createdAt, batch.id.uuidString,
                    ]
                )
            } else {
                try execute("DELETE FROM ai_descriptions WHERE footage_id = ?;", params: [item])
            }
        }
    }

    /// The newest batch that has not been undone.
    func latestAIBatch() throws -> AIBatch? {
        let rows = try query("""
        SELECT id, model, created_at,
               (SELECT COUNT(*) FROM ai_batch_items WHERE batch_id = ai_batches.id) AS items
        FROM ai_batches WHERE undone_at IS NULL ORDER BY created_at DESC LIMIT 1;
        """)
        guard let row = rows.first, let id = row["id"].flatMap(UUID.init(uuidString:)) else { return nil }
        return AIBatch(
            id: id, model: row["model"] ?? "",
            createdAt: Date(timeIntervalSince1970: row["created_at"].flatMap(Double.init) ?? 0),
            itemCount: row["items"].flatMap(Int.init) ?? 0
        )
    }

    /// Puts tags and descriptions back to what they were before the batch, except where the user has changed
    /// something by hand since. All of it or nothing. Returns how many items it was.
    @discardableResult
    func undoAIBatch(_ batchID: UUID) throws -> Int {
        let batch = batchID.uuidString
        var count = 0
        try inTransaction {
            guard try !query("SELECT id FROM ai_batches WHERE id = ? AND undone_at IS NULL;", params: [batch]).isEmpty
            else { return }
            // Only the row the batch wrote: the same tag added by hand since has another source and stays.
            try execute(
                """
                DELETE FROM tags WHERE EXISTS (
                    SELECT 1 FROM ai_batch_tags c WHERE c.batch_id = ? AND c.change = 'added'
                    AND c.footage_id = tags.footage_id AND c.category = tags.category
                    AND c.value = tags.value AND c.source = tags.source
                );
                """,
                params: [batch]
            )
            try execute(
                """
                INSERT INTO tags (footage_id, category, value, source)
                SELECT footage_id, category, value, source FROM ai_batch_tags c
                WHERE batch_id = ? AND change = 'removed' AND NOT EXISTS (
                    SELECT 1 FROM tags t WHERE t.footage_id = c.footage_id AND t.category = c.category
                    AND t.value = c.value
                );
                """,
                params: [batch]
            )
            try execute("DELETE FROM ai_descriptions WHERE batch_id = ?;", params: [batch])
            try execute(
                """
                INSERT OR IGNORE INTO ai_descriptions
                    (footage_id, caption_zh, caption_en, model, prompt_version, created_at, batch_id)
                SELECT footage_id, caption_zh, caption_en, model, prompt_version, created_at, previous_batch_id
                FROM ai_batch_items WHERE batch_id = ? AND caption_zh IS NOT NULL;
                """,
                params: [batch]
            )
            try execute("UPDATE ai_batches SET undone_at = ? WHERE id = ?;", params: [Date(), batch])
            count = try query("SELECT footage_id FROM ai_batch_items WHERE batch_id = ?;", params: [batch]).count
        }
        return count
    }

    func aiState(of id: UUID) throws -> (tags: [TagAssignment], description: AIDescription?) {
        (try tags(for: id), try descriptions(where: "WHERE footage_id = ?", params: [id.uuidString])[id])
    }

    private func descriptions(where condition: String = "", params: [Any] = []) throws -> [UUID: AIDescription] {
        let rows = try query(
            "SELECT footage_id, caption_zh, caption_en, model, prompt_version, created_at FROM ai_descriptions \(condition);",
            params: params
        )
        var result: [UUID: AIDescription] = [:]
        for row in rows {
            guard let id = row["footage_id"].flatMap(UUID.init(uuidString:)) else { continue }
            result[id] = AIDescription(
                zh: row["caption_zh"] ?? "", en: row["caption_en"] ?? "", model: row["model"] ?? "",
                promptVersion: row["prompt_version"].flatMap(Int.init) ?? 0,
                createdAt: Date(timeIntervalSince1970: row["created_at"].flatMap(Double.init) ?? 0)
            )
        }
        return result
    }

    /// Every stored row, also when one tag is there from two sources.
    private func storedTags(for id: UUID) throws -> Set<TagAssignment> {
        Set(try query("SELECT category, value, source FROM tags WHERE footage_id = ?;", params: [id.uuidString]).map {
            TagAssignment(category: $0["category"] ?? "", value: $0["value"] ?? "", source: $0["source"] ?? "user")
        })
    }

    private func insertTag(_ tag: TagAssignment, for id: UUID) throws {
        try execute(
            "INSERT INTO tags (footage_id, category, value, source) VALUES (?, ?, ?, ?);",
            params: [id.uuidString, tag.category, tag.value, tag.source]
        )
    }

    private func allTags() throws -> [UUID: [TagAssignment]] {
        let rows = try query("SELECT footage_id, category, value, source FROM tags;")
        var result: [UUID: [TagAssignment]] = [:]
        for row in rows {
            guard let id = row["footage_id"].flatMap(UUID.init(uuidString:)) else { continue }
            result[id, default: []].append(
                TagAssignment(category: row["category"] ?? "", value: row["value"] ?? "", source: row["source"] ?? "user")
            )
        }
        return result.mapValues { TagAssignment.uniqued($0) }
    }

    private func tags(for id: UUID) throws -> [TagAssignment] {
        TagAssignment.uniqued(
            try query(
                "SELECT category, value, source FROM tags WHERE footage_id = ?;",
                params: [id.uuidString]
            ).map {
                TagAssignment(category: $0["category"] ?? "", value: $0["value"] ?? "", source: $0["source"] ?? "user")
            }
        )
    }

    private func replaceTags(footageID: UUID, tags: [TagAssignment]) throws {
        try execute("DELETE FROM tags WHERE footage_id = ?;", params: [footageID.uuidString])
        for tag in TagAssignment.uniqued(tags) {
            try execute(
                "INSERT INTO tags (footage_id, category, value, source) VALUES (?, ?, ?, ?);",
                params: [footageID.uuidString, tag.category, tag.value, tag.source]
            )
        }
    }

    private func encodeMetadata(_ capture: MediaMetadataSnapshot) -> String? {
        let capture = capture.sanitized()
        var object: [String: Any] = [:]
        if let capturedAt = capture.capturedAt {
            object["capturedAt"] = capturedAt.timeIntervalSince1970
        }
        if let capturedAtLocal = capture.capturedAtLocal, !capturedAtLocal.isEmpty {
            object["capturedAtLocal"] = capturedAtLocal
        }
        if capture.capturedAtHasTimeZone {
            object["capturedAtHasTimeZone"] = true
        }
        if let source = capture.capturedAtSource {
            object["capturedAtSource"] = source.rawValue
        }
        if let latitude = capture.latitude {
            object["latitude"] = latitude
        }
        if let longitude = capture.longitude {
            object["longitude"] = longitude
        }
        if let altitude = capture.altitude {
            object["altitude"] = altitude
        }
        if let gpsSource = capture.gpsSource {
            object["gpsSource"] = gpsSource.rawValue
        }
        guard !object.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decodeCapture(_ raw: String?) -> MediaMetadataSnapshot {
        guard let raw, let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return MediaMetadataSnapshot() }
        var snapshot = MediaMetadataSnapshot()
        snapshot.capturedAt = doubleValue(object["capturedAt"]).map(Date.init(timeIntervalSince1970:))
        snapshot.capturedAtLocal = object["capturedAtLocal"] as? String
        snapshot.capturedAtHasTimeZone = (object["capturedAtHasTimeZone"] as? Bool)
            ?? ((object["capturedAtHasTimeZone"] as? NSNumber)?.boolValue ?? false)
        if let rawSource = object["capturedAtSource"] as? String {
            snapshot.capturedAtSource = CaptureTimeSource(rawValue: rawSource)
        }
        snapshot.latitude = doubleValue(object["latitude"])
        snapshot.longitude = doubleValue(object["longitude"])
        snapshot.altitude = doubleValue(object["altitude"])
        if let rawGPS = object["gpsSource"] as? String {
            snapshot.gpsSource = GPSSource(rawValue: rawGPS)
        } else if snapshot.hasGPS {
            snapshot.gpsSource = .header
        }
        return snapshot
    }

    private func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let number as Double: return number
        case let number as Int: return Double(number)
        default: return nil
        }
    }

    /// Holds the lock throughout: another thread's statements would end up in this transaction, and its own fail.
    private func inTransaction(_ body: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !hasMoved else { throw WarehouseDBError.missing(rootURL.path) }
        try execute("BEGIN IMMEDIATE;")
        do {
            try body()
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func execute(_ sql: String, params: [Any] = []) throws {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(sql, params: params)
        defer { sqlite3_finalize(statement) }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            if status == SQLITE_ROW { continue }
            throw WarehouseDBError.executeFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func query(_ sql: String, params: [Any] = []) throws -> [[String: String]] {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(sql, params: params)
        defer { sqlite3_finalize(statement) }
        var rows: [[String: String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String: String] = [:]
            let count = sqlite3_column_count(statement)
            for index in 0..<count {
                let name = String(cString: sqlite3_column_name(statement, index))
                if sqlite3_column_type(statement, index) == SQLITE_NULL {
                    row[name] = ""
                } else if let text = sqlite3_column_text(statement, index) {
                    row[name] = String(cString: text)
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func prepare(_ sql: String, params: [Any]) throws -> OpaquePointer? {
        guard db != nil else { throw WarehouseDBError.closed }
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) != SQLITE_OK {
            throw WarehouseDBError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        for (offset, param) in params.enumerated() {
            bind(statement, index: Int32(offset + 1), param)
        }
        return statement
    }

    private func bind(_ statement: OpaquePointer?, index: Int32, _ param: Any) {
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if param is NSNull {
            sqlite3_bind_null(statement, index)
            return
        }
        switch param {
        case let value as String:
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        case let value as Int64:
            sqlite3_bind_int64(statement, index, value)
        case let value as Int:
            sqlite3_bind_int64(statement, index, Int64(value))
        case let value as Double:
            sqlite3_bind_double(statement, index, value)
        case let value as Date:
            sqlite3_bind_double(statement, index, value.timeIntervalSince1970)
        default:
            let mirror = Mirror(reflecting: param)
            if mirror.displayStyle == .optional {
                if let child = mirror.children.first {
                    bind(statement, index: index, child.value)
                } else {
                    sqlite3_bind_null(statement, index)
                }
                return
            }
            sqlite3_bind_text(statement, index, "\(param)", -1, SQLITE_TRANSIENT)
        }
    }
}

/// One run of AI tagging, the unit that can be undone. Spans warehouses under the same id.
struct AIBatch: Equatable, Sendable {
    var id = UUID()
    var model: String
    var createdAt = Date()
    var itemCount = 0
}

enum WarehouseDBError: Error, LocalizedError {
    case openFailed(String)
    case prepareFailed(String)
    case executeFailed(String)
    case closed
    case itemGone
    case missing(String)

    var errorDescription: String? {
        switch self {
        case .closed: return String(localized: "warehouse.db.closed")
        case .itemGone: return String(localized: "warehouse.db.itemGone")
        case .missing(let path):
            return String(format: String(localized: "warehouse.db.missing"), locale: .current, path)
        case .openFailed(let message): return message
        case .prepareFailed(let message): return message
        case .executeFailed(let message): return message
        }
    }
}

extension Footage {
    func snapshot() -> FootageSnapshot {
        FootageSnapshot(
            id: id,
            relativePath: relativePath,
            filename: filename,
            size: size,
            mtime: mtime,
            contentHash: contentHash,
            phash: phash,
            status: status,
            tags: tags,
            userNotes: userNotes,
            parentID: parentID,
            duration: duration,
            width: width,
            height: height,
            capturedAt: capturedAt,
            needsReanalysis: false,
            capturedAtLocal: capturedAtLocal,
            capturedAtHasTimeZone: capturedAtHasTimeZone,
            capturedAtSource: capturedAtSource,
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            gpsSource: gpsSource
        )
    }
}
