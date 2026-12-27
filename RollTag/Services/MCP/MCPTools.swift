import Foundation

/// What the MCP tools are allowed to see at one moment. Built on the main actor from `AppModel`:
/// `warehouses` already contains only warehouses that are allowed, online and not being ejected.
struct MCPSnapshot {
    var enabled: Bool
    var shareGPS: Bool
    var warehouses: [WarehouseRuntime]
    var catalog: TagCatalog
    var glossary: KeywordGlossary
    /// Roots of every other warehouse RollTag knows: not allowed, offline, or ejecting / ejected.
    var hiddenRoots: [String] = []

    /// The same snapshot without any footage that belongs to a folder the user did not share. Touches the disk
    /// (symlinks, nested `.rolltag`), so it runs off the main actor, at the start of every tool call.
    func applyingBoundaries() -> MCPSnapshot {
        let boundary = MCPBoundary(visibleRootPaths: warehouses.map(\.preference.path), hiddenRootPaths: hiddenRoots)
        var next = self
        next.warehouses = warehouses.compactMap(boundary.filtered)
        return next
    }

    static let disabled = MCPSnapshot(
        enabled: false, shareGPS: false, warehouses: [], catalog: TagCatalog(categories: []), glossary: .empty
    )

    /// Same permissions as `other`: used to drop an answer computed before the user changed a switch or ejected a disk.
    func samePermissions(as other: MCPSnapshot) -> Bool {
        enabled == other.enabled
            && shareGPS == other.shareGPS
            && warehouses.map(\.preference.id) == other.warehouses.map(\.preference.id)
            && warehouses.map(\.preference.path) == other.warehouses.map(\.preference.path)
            && hiddenRoots == other.hiddenRoots
    }
}

/// An MCP `CallToolResult`.
struct MCPToolResult {
    var content: [[String: Any]]
    var isError: Bool

    var json: [String: Any] { ["content": content, "isError": isError] }

    static func error(_ message: String) -> MCPToolResult {
        MCPToolResult(content: [["type": "text", "text": message]], isError: true)
    }

    static func object(_ value: Any) -> MCPToolResult {
        MCPToolResult(content: [["type": "text", "text": MCPJSON.string(value)]], isError: false)
    }
}

enum MCPJSON {
    static func string(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

private struct MCPArgumentError: Error {
    var message: String
    init(_ message: String) { self.message = message }
}

/// Read-only tool implementations. Pure functions of a snapshot plus, for thumbnails, reading stored JPEGs.
/// Nothing here opens a database or writes a file.
enum MCPTools {
    static let searchDefaultLimit = 50
    static let searchMaxLimit = 200
    static let groupDefaultLimit = 20
    static let groupMaxLimit = 100
    static let tagsDefaultLimit = 200
    static let tagsMaxLimit = 1000
    static let maxDetailIDs = 50
    static let maxThumbnails = 12
    static let maxThumbnailBytes = 1_500_000
    static let maxThumbnailTotalBytes = 3_000_000
    static let maxGroupMembers = 50
    static let maxNotesLength = 4000
    static let maxQueryWords = 16

    static let names = [
        "list_warehouses", "list_tags", "search_media", "get_media",
        "get_thumbnails", "list_duplicates", "find_retouches",
    ]

    static func call(_ name: String, arguments: [String: Any], snapshot: MCPSnapshot) -> MCPToolResult {
        guard snapshot.enabled else {
            return .error(MCPMessages.disabled)
        }
        let snapshot = snapshot.applyingBoundaries()
        do {
            try Task.checkCancellation()
            switch name {
            case "list_warehouses": return listWarehouses(snapshot)
            case "list_tags": return try listTags(arguments, snapshot)
            case "search_media": return try searchMedia(arguments, snapshot)
            case "get_media": return try getMedia(arguments, snapshot)
            case "get_thumbnails": return try getThumbnails(arguments, snapshot)
            case "list_duplicates": return try listDuplicates(arguments, snapshot)
            case "find_retouches": return try findRetouches(arguments, snapshot)
            default: return .error("Unknown tool: \(name)")
            }
        } catch let error as MCPArgumentError {
            return .error(error.message)
        } catch is CancellationError {
            return .error(MCPMessages.busy)
        } catch {
            return .error("RollTag could not answer this request.")
        }
    }

    // MARK: - GPS-safe view of the data

    /// Footage as the client may see it. With GPS off, coordinates go away, and so do the tags that can carry a
    /// reverse-geocoded place name: every `path` tag (geocoded places are stored with that source, including their
    /// dictionary / catalog expansions) and every free-text AI keyword (the tagging model is given the place name,
    /// and the keyword outlives cleared coordinates or a duplicate merge onto a file without GPS). AI tags that are
    /// ids from the built-in catalog stay: that vocabulary has no proper nouns. This runs before searching and
    /// counting, so hidden tags cannot be probed either.
    /// A local model's description stays: it was written from the pictures alone, without the place, and says no
    /// more than the thumbnails the client may look at.
    static func visibleFootage(_ warehouse: WarehouseRuntime, shareGPS: Bool, catalog: TagCatalog) -> [Footage] {
        guard !shareGPS else { return warehouse.footage }
        let catalogKeys = Set(catalog.categories.flatMap { category in
            category.tags.map { "\(category.id)/\($0.id)" }
        })
        return warehouse.footage.map { redacted($0, catalogKeys: catalogKeys) }
    }

    private static func redacted(_ footage: Footage, catalogKeys: Set<String>) -> Footage {
        var next = footage
        next.tags = footage.tags.filter { tag in
            switch tag.source {
            case "user":
                return true
            case "ai":
                return !tag.isCustom && catalogKeys.contains(tag.identityKey)
            default:
                return false
            }
        }
        next.latitude = nil
        next.longitude = nil
        next.altitude = nil
        next.gpsSource = nil
        return next
    }

    // MARK: - Tools

    private static func listWarehouses(_ snapshot: MCPSnapshot) -> MCPToolResult {
        let rows: [[String: Any]] = snapshot.warehouses.map { warehouse in
            let footage = visibleFootage(warehouse, shareGPS: snapshot.shareGPS, catalog: snapshot.catalog)
            let available = footage.filter { $0.status == .available }
            let tagged = available.filter { !$0.tags.isEmpty }.count
            var counts: [String: Int] = [:]
            counts["available"] = available.count
            counts["missing"] = footage.count - available.count
            counts["videos"] = available.filter { $0.mediaKind == .video }.count
            counts["photos"] = available.filter { $0.mediaKind == .image }.count
            counts["audio"] = available.filter { $0.mediaKind == .audio }.count
            counts["tagged"] = tagged
            counts["untagged"] = available.count - tagged
            let row: [String: Any] = [
                "id": warehouse.id.uuidString,
                "name": warehouse.preference.name,
                "online": true,
                "counts": counts,
            ]
            return row
        }
        var result: [String: Any] = ["warehouses": rows, "gps_shared": snapshot.shareGPS]
        if rows.isEmpty {
            result["note"] = "No warehouse is visible. The user chooses which warehouses AI apps may read in RollTag → Settings → AI 連線 (MCP), and a warehouse must be connected (not ejected or unplugged)."
        }
        return .object(result)
    }

    private static func listTags(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> MCPToolResult {
        let warehouses = try scopedWarehouses(args, snapshot)
        let folder = try string(args, "folder")
        let limit = try integer(args, "limit", default: tagsDefaultLimit, max: tagsMaxLimit)
        let offset = try integer(args, "offset", default: 0, min: 0, max: Int.max)
        var counts: [String: (tag: TagAssignment, count: Int)] = [:]
        for warehouse in warehouses {
            for footage in visibleFootage(warehouse, shareGPS: snapshot.shareGPS, catalog: snapshot.catalog) {
                try Task.checkCancellation()
                guard footage.status == .available, inFolder(footage, folder) else { continue }
                for tag in TagAssignment.uniqued(footage.tags) {
                    counts[tag.identityKey, default: (tag, 0)].count += 1
                }
            }
        }
        let sorted = counts.sorted { lhs, rhs in
            lhs.value.count != rhs.value.count ? lhs.value.count > rhs.value.count : lhs.key < rhs.key
        }
        let rows: [[String: Any]] = page(sorted, offset: offset, limit: limit).map { key, value in
            var row = tagNames(value.tag, catalog: snapshot.catalog)
            row["count"] = value.count
            return row
        }
        return .object(["total": sorted.count, "offset": offset, "tags": rows])
    }

    private static func searchMedia(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> MCPToolResult {
        let warehouses = try scopedWarehouses(args, snapshot)
        let folder = try string(args, "folder")
        let query = try string(args, "query") ?? ""
        guard query.count <= 500 else { throw MCPArgumentError("query is too long (500 characters max).") }
        let all = try stringArray(args, "tags_all")
        let any = try stringArray(args, "tags_any")
        let limit = try integer(args, "limit", default: searchDefaultLimit, max: searchMaxLimit)
        let offset = try integer(args, "offset", default: 0, min: 0, max: Int.max)

        var kind: MediaKind?
        if let raw = try string(args, "kind") {
            switch raw {
            case "video": kind = .video
            case "photo", "image": kind = .image
            case "audio": kind = .audio
            default: throw MCPArgumentError("kind must be one of: video, photo, audio.")
            }
        }
        let status = try string(args, "status") ?? "available"
        guard ["available", "missing", "all"].contains(status) else {
            throw MCPArgumentError("status must be one of: available, missing, all.")
        }
        let from = try dateBound(args, "from", endOfDay: false)
        let to = try dateBound(args, "to", endOfDay: true)

        let tokens = SearchService.tokenize(query)
        guard tokens.count <= maxQueryWords else {
            throw MCPArgumentError("query has too many words (\(maxQueryWords) max). Search for fewer words at a time.")
        }
        let sortName = try string(args, "sort") ?? (tokens.isEmpty ? "captured_at" : "relevance")
        let sorts: [String: LibrarySort] = [
            "relevance": .relevance, "filename": .filename, "captured_at": .capturedAt, "modified": .modified,
            "duration": .duration, "size": .size, "kind": .kind,
        ]
        guard let sort = sorts[sortName] else {
            throw MCPArgumentError("sort must be one of: \(sorts.keys.sorted().joined(separator: ", ")).")
        }
        var ascending = sort.defaultAscending
        if let order = try string(args, "order") {
            guard order == "asc" || order == "desc" else { throw MCPArgumentError("order must be asc or desc.") }
            ascending = order == "asc"
        }

        let allKeys = all.map(normalizedTagQuery)
        let anyKeys = any.map(normalizedTagQuery)
        let dayClock = (from != nil || to != nil) ? clockFormatter() : nil

        var items: [(Footage, SearchService.Context)] = []
        for warehouse in warehouses {
            let context = SearchService.Context(warehouseName: warehouse.preference.name, warehousePath: "", isOnline: true)
            for footage in visibleFootage(warehouse, shareGPS: snapshot.shareGPS, catalog: snapshot.catalog) {
                try Task.checkCancellation()
                switch status {
                case "available": guard footage.status == .available else { continue }
                case "missing": guard footage.status == .missing else { continue }
                default: break
                }
                if let kind, footage.mediaKind != kind { continue }
                guard inFolder(footage, folder) else { continue }
                if let dayClock {
                    guard let key = captureKey(footage, formatter: dayClock) else { continue }
                    if let from, key < from { continue }
                    if let to, key > to { continue }
                }
                if !allKeys.isEmpty || !anyKeys.isEmpty {
                    let keys = footage.tags.map { tagMatchKeys($0, catalog: snapshot.catalog) }
                    let has: (String) -> Bool = { wanted in keys.contains { $0.contains(wanted) } }
                    guard allKeys.allSatisfy(has) else { continue }
                    if !anyKeys.isEmpty, !anyKeys.contains(where: has) { continue }
                }
                items.append((footage, context))
            }
        }

        let ranked = SearchService.rank(
            query: query, items: items, catalog: snapshot.catalog, glossary: snapshot.glossary,
            isCancelled: { Task.isCancelled }
        )
        try Task.checkCancellation()
        var ordered = SearchService.ordered(ranked, sort: sort, ascending: ascending)
        if sort == .capturedAt, !snapshot.shareGPS {
            ordered = sortedByReturnedTime(ordered, ascending: ascending) { $0.footage }
        }
        let rows = page(ordered, offset: offset, limit: limit).map { item -> [String: Any] in
            var row = summary(item.footage, shareGPS: snapshot.shareGPS)
            row["warehouse"] = item.warehouseName
            row["tags"] = TagAssignment.uniqued(item.footage.tags).map(\.identityKey)
            return row
        }
        return .object(["total": ordered.count, "offset": offset, "returned": rows.count, "items": rows])
    }

    private static func getMedia(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> MCPToolResult {
        let ids = try idList(args, max: maxDetailIDs)
        let found = lookup(ids, snapshot)
        var items: [[String: Any]] = []
        var notFound: [String] = []
        for raw in ids {
            guard let id = UUID(uuidString: raw), let (warehouse, footage) = found[id] else {
                notFound.append(raw)
                continue
            }
            var row = summary(footage, shareGPS: snapshot.shareGPS)
            row["warehouse"] = warehouse.preference.name
            row["size_bytes"] = footage.size
            if let width = footage.width, let height = footage.height {
                row["width"] = width
                row["height"] = height
            }
            if let source = footage.capturedAtSource { row["captured_at_source"] = source.rawValue }
            row["notes"] = String(footage.userNotes.prefix(maxNotesLength))
            if let description = footage.aiDescription {
                var entry = ["zh": description.zh, "model": description.model]
                if !description.en.isEmpty { entry["en"] = description.en }
                row["ai_description"] = entry
            }
            row["tags"] = TagAssignment.uniqued(footage.tags).map { tag -> [String: Any] in
                var entry = tagNames(tag, catalog: snapshot.catalog)
                entry["source"] = tag.source
                return entry
            }
            if let parent = footage.parentID, warehouse.footageByID[parent] != nil {
                row["trimmed_from"] = parent.uuidString
            }
            if snapshot.shareGPS, let latitude = footage.latitude, let longitude = footage.longitude {
                var gps: [String: Any] = ["latitude": latitude, "longitude": longitude]
                if let altitude = footage.altitude { gps["altitude"] = altitude }
                if let source = footage.gpsSource { gps["source"] = source.rawValue }
                row["gps"] = gps
            }
            items.append(row)
        }
        var result: [String: Any] = ["items": items]
        if !notFound.isEmpty { result["not_found"] = notFound }
        return .object(result)
    }

    private static func getThumbnails(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> MCPToolResult {
        let ids = try idList(args, max: maxThumbnails)
        let found = lookup(ids, snapshot)
        var images: [[String: Any]] = []
        var shown: [[String: Any]] = []
        var notFound: [String] = []
        var noThumbnail: [String] = []
        var total = 0
        for raw in ids {
            guard let id = UUID(uuidString: raw), let (warehouse, footage) = found[id] else {
                notFound.append(raw)
                continue
            }
            guard footage.status == .available,
                  let data = storedThumbnail(root: warehouse.preference.url, id: id),
                  total + data.count <= maxThumbnailTotalBytes
            else {
                noThumbnail.append(raw)
                continue
            }
            total += data.count
            images.append(["type": "image", "data": data.base64EncodedString(), "mimeType": "image/jpeg"])
            shown.append(["image": images.count, "id": id.uuidString, "filename": footage.filename])
        }
        var result: [String: Any] = ["images": shown]
        if !notFound.isEmpty { result["not_found"] = notFound }
        if !noThumbnail.isEmpty {
            result["no_thumbnail"] = noThumbnail
            result["no_thumbnail_note"] = "RollTag only serves thumbnails it has already stored; it creates one when the item is first shown in the app."
        }
        let text: [String: Any] = ["type": "text", "text": MCPJSON.string(result)]
        return MCPToolResult(content: [text] + images, isError: false)
    }

    private static func listDuplicates(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> MCPToolResult {
        let warehouses = try scopedWarehouses(args, snapshot)
        let scopes = try folderScopes(args, warehouses)
        let limit = try integer(args, "limit", default: groupDefaultLimit, max: groupMaxLimit)
        let offset = try integer(args, "offset", default: 0, min: 0, max: Int.max)
        let visible = warehouses.map { $0.updating(footage: visibleFootage($0, shareGPS: snapshot.shareGPS, catalog: snapshot.catalog)) }
        let groups = DuplicateIndex.resolve(warehouses: visible, scopes: scopes).sorted { lhs, rhs in
            let left = lhs.members.first?.relativePath ?? ""
            let right = rhs.members.first?.relativePath ?? ""
            return left != right ? left < right : lhs.id.uuidString < rhs.id.uuidString
        }
        let rows: [[String: Any]] = page(groups, offset: offset, limit: limit).map { group in
            [
                "id": group.id.uuidString,
                "warehouse_id": group.warehouseID.uuidString,
                "member_count": group.members.count,
                "members": group.members.prefix(maxGroupMembers).map { footage -> [String: Any] in
                    var row = summary(footage, shareGPS: snapshot.shareGPS)
                    row["size_bytes"] = footage.size
                    return row
                },
            ]
        }
        return .object(["total": groups.count, "offset": offset, "groups": rows])
    }

    private static func findRetouches(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> MCPToolResult {
        let warehouses = try scopedWarehouses(args, snapshot)
        let scopes = try folderScopes(args, warehouses)
        let limit = try integer(args, "limit", default: groupDefaultLimit, max: groupMaxLimit)
        let offset = try integer(args, "offset", default: 0, min: 0, max: Int.max)
        // Matching needs the real GPS and tags; only the output is redacted.
        var pairs = RetouchIndex.resolve(warehouses: warehouses, scopes: scopes, isCancelled: { Task.isCancelled })
        try Task.checkCancellation()
        if !snapshot.shareGPS {
            pairs = sortedByReturnedTime(pairs, ascending: true) { $0.edited }
        }
        let rows: [[String: Any]] = page(pairs, offset: offset, limit: limit).map { pair in
            [
                "warehouse_id": pair.warehouseID.uuidString,
                "original": summary(pair.original, shareGPS: snapshot.shareGPS),
                "retouch": summary(pair.edited, shareGPS: snapshot.shareGPS),
                "hash_distance": pair.distance,
            ]
        }
        return .object(["total": pairs.count, "offset": offset, "pairs": rows])
    }

    // MARK: - Helpers

    private static func summary(_ footage: Footage, shareGPS: Bool) -> [String: Any] {
        var row: [String: Any] = [
            "id": footage.id.uuidString,
            "warehouse_id": footage.warehouseID.uuidString,
            "filename": footage.filename,
            "relative_path": footage.relativePath,
            "kind": kindName(footage.mediaKind),
            "status": footage.status.rawValue,
        ]
        let local = footage.capturedAtLocal.flatMap { $0.isEmpty ? nil : $0 }
        if let local { row["captured_at_local"] = local }
        // UTC next to the camera's wall clock would give away the time zone, so without GPS sharing only one is sent.
        if let date = footage.capturedAt, shareGPS || local == nil {
            row["captured_at"] = date.ISO8601Format()
        }
        if let duration = footage.duration, duration.isFinite { row["duration_seconds"] = (duration * 10).rounded() / 10 }
        return row
    }

    /// Without GPS sharing the client sees the camera clock (UTC only when there is none), so date order follows
    /// that value: ordering by UTC would give away the offset between two files. Undated files go last.
    private static func sortedByReturnedTime<T>(_ items: [T], ascending: Bool, footage: (T) -> Footage) -> [T] {
        let keyed = items.enumerated().map { offset, item -> (key: String?, offset: Int, item: T) in
            let file = footage(item)
            let local = file.capturedAtLocal.flatMap { $0.isEmpty ? nil : String($0.prefix(19)) }
            return (local ?? file.capturedAt.map { String($0.ISO8601Format().prefix(19)) }, offset, item)
        }
        return keyed.sorted { lhs, rhs in
            switch (lhs.key, rhs.key) {
            case let (left?, right?) where left != right: return ascending ? left < right : left > right
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let order = footage(lhs.item).filename.localizedStandardCompare(footage(rhs.item).filename)
                return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
            }
        }
        .map(\.item)
    }

    static func kindName(_ kind: MediaKind) -> String {
        switch kind {
        case .video: return "video"
        case .image: return "photo"
        case .audio: return "audio"
        }
    }

    private static func tagNames(_ tag: TagAssignment, catalog: TagCatalog) -> [String: Any] {
        var row: [String: Any] = ["tag": tag.identityKey, "category": tag.category, "value": tag.value]
        guard let category = catalog.categories.first(where: { $0.id == tag.category }) else {
            row["name_zh_hant"] = tag.value
            row["name_en"] = tag.value
            return row
        }
        row["category_name_zh_hant"] = category.localizedName(locale: "zh-Hant")
        row["category_name_en"] = category.localizedName(locale: "en")
        let definition = category.tags.first { $0.id == tag.value }
        row["name_zh_hant"] = definition?.localizedName(locale: "zh-Hant") ?? tag.value
        row["name_en"] = definition?.localizedName(locale: "en") ?? tag.value
        return row
    }

    private static func normalizedTagQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Every spelling a tag filter may use for this tag: stored id, value, category, and both display names.
    static func tagMatchKeys(_ tag: TagAssignment, catalog: TagCatalog) -> Set<String> {
        var keys: Set<String> = [tag.identityKey.lowercased(), tag.value.lowercased(), tag.category.lowercased()]
        if let category = catalog.categories.first(where: { $0.id == tag.category }) {
            let categoryNames = category.names.values.map { $0.lowercased() }
            keys.formUnion(categoryNames)
            if let definition = category.tags.first(where: { $0.id == tag.value }) {
                for (locale, name) in definition.names {
                    keys.insert(name.lowercased())
                    if let categoryName = category.names[locale] {
                        keys.insert("\(categoryName)/\(name)".lowercased())
                    }
                }
            }
        }
        return keys
    }

    private static func inFolder(_ footage: Footage, _ folder: String?) -> Bool {
        guard let folder else { return true }
        return WarehouseFolderTree.contains(directoryPath: footage.directoryPath, folder: folder)
    }

    private static func folderScopes(_ args: [String: Any], _ warehouses: [WarehouseRuntime]) throws -> Set<FolderRef> {
        guard let folder = try string(args, "folder") else { return [] }
        return Set(warehouses.map { FolderRef(warehouseID: $0.id, relativePath: folder) })
    }

    private static func scopedWarehouses(_ args: [String: Any], _ snapshot: MCPSnapshot) throws -> [WarehouseRuntime] {
        guard let wanted = try string(args, "warehouse") else { return snapshot.warehouses }
        let matches = snapshot.warehouses.filter {
            $0.id.uuidString.caseInsensitiveCompare(wanted) == .orderedSame
                || $0.preference.name.caseInsensitiveCompare(wanted) == .orderedSame
        }
        // Same answer for "does not exist", "not allowed" and "offline".
        guard !matches.isEmpty else {
            throw MCPArgumentError("No visible warehouse matches that id or name. Call list_warehouses to see which ones are available.")
        }
        return matches
    }

    private static func lookup(_ ids: [String], _ snapshot: MCPSnapshot) -> [UUID: (WarehouseRuntime, Footage)] {
        var result: [UUID: (WarehouseRuntime, Footage)] = [:]
        let wanted = Set(ids.compactMap(UUID.init(uuidString:)))
        for warehouse in snapshot.warehouses {
            let hits = wanted.filter { warehouse.footageByID[$0] != nil }
            guard !hits.isEmpty else { continue }
            let visible = visibleFootage(warehouse, shareGPS: snapshot.shareGPS, catalog: snapshot.catalog)
            for footage in visible where hits.contains(footage.id) {
                result[footage.id] = (warehouse, footage)
            }
        }
        return result
    }

    private static func page<T>(_ items: [T], offset: Int, limit: Int) -> [T] {
        guard offset < items.count else { return [] }
        return Array(items[offset..<offset + min(limit, items.count - offset)])
    }

    private static func string(_ args: [String: Any], _ key: String) throws -> String? {
        guard let value = args[key], !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw MCPArgumentError("\(key) must be a string.") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stringArray(_ args: [String: Any], _ key: String) throws -> [String] {
        guard let value = args[key], !(value is NSNull) else { return [] }
        guard let list = value as? [String], list.count <= 100 else {
            throw MCPArgumentError("\(key) must be an array of strings (100 max).")
        }
        return list.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func integer(
        _ args: [String: Any], _ key: String, default fallback: Int, min lower: Int = 1, max upper: Int
    ) throws -> Int {
        guard let value = args[key], !(value is NSNull) else { return fallback }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue == number.doubleValue.rounded(),
              abs(number.doubleValue) < 1e15
        else { throw MCPArgumentError("\(key) must be an integer.") }
        let int = number.intValue
        guard int >= lower else { throw MCPArgumentError("\(key) must be at least \(lower).") }
        return Swift.min(int, upper)
    }

    private static func idList(_ args: [String: Any], max upper: Int) throws -> [String] {
        guard let list = args["ids"] as? [String], !list.isEmpty else {
            throw MCPArgumentError("ids must be a non-empty array of media id strings.")
        }
        guard list.count <= upper else { throw MCPArgumentError("Too many ids: \(upper) max per call.") }
        return list
    }

    /// `from` / `to` compare against the capture time as a `yyyy-MM-dd'T'HH:mm:ss` wall-clock string.
    private static func dateBound(_ args: [String: Any], _ key: String, endOfDay: Bool) throws -> String? {
        guard let raw = try string(args, key) else { return nil }
        let day = #"^\d{4}-\d{2}-\d{2}$"#
        let full = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"#
        if raw.range(of: day, options: .regularExpression) != nil {
            return raw + (endOfDay ? "T23:59:59" : "T00:00:00")
        }
        if raw.range(of: full, options: .regularExpression) != nil { return raw }
        throw MCPArgumentError("\(key) must look like 2026-10-31 or 2026-10-31T18:30:00.")
    }

    private static func clockFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }

    private static func captureKey(_ footage: Footage, formatter: DateFormatter) -> String? {
        if let local = footage.capturedAtLocal, !local.isEmpty { return String(local.prefix(19)) }
        return footage.capturedAt.map(formatter.string(from:))
    }

    // MARK: - Thumbnails

    /// Bytes of an already stored thumbnail, or nil. Read only; never generates, rewrites or deletes.
    static func storedThumbnail(root: URL, id: UUID) -> Data? {
        // The root may sit under a symlink; nothing below it may be one (`.rolltag`, `thumbs`, or the file).
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return nil }
        defer { close(rootFD) }
        let sidecarFD = openat(rootFD, MediaConstants.rolltagDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sidecarFD >= 0 else { return nil }
        defer { close(sidecarFD) }
        let thumbsFD = openat(sidecarFD, MediaConstants.thumbsDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard thumbsFD >= 0 else { return nil }
        defer { close(thumbsFD) }
        let fd = openat(thumbsFD, "\(id.uuidString).jpg", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= maxThumbnailBytes,
              let data = try? handle.readToEnd()
        else { return nil }
        return strippingJPEGMetadata(data)
    }

    /// Drops APP1–APP15 and comment segments (EXIF, XMP, IPTC), in memory. nil if the bytes are not a JPEG.
    static func strippingJPEGMetadata(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var out: [UInt8] = [0xFF, 0xD8]
        var index = 2
        while index + 4 <= bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            if marker == 0xFF { index += 1; continue }
            if marker == 0xDA {
                out.append(contentsOf: bytes[index...])
                return Data(out)
            }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            let end = index + 2 + length
            guard length >= 2, end <= bytes.count else { return nil }
            let isMetadata = (0xE1...0xEF).contains(marker) || marker == 0xFE
            if !isMetadata { out.append(contentsOf: bytes[index..<end]) }
            index = end
        }
        return nil
    }
}

enum MCPMessages {
    static let disabled = "RollTag's AI connection is turned off. Ask the user to open RollTag → Settings → AI 連線 (MCP) and turn on \"Allow AI apps to read RollTag\", then try again."
    static let notRunning = "RollTag isn't running (or isn't answering). Ask the user to open RollTag.app and keep it open, and to check that Settings → AI 連線 (MCP) is turned on, then try again. There is no need to restart this MCP server."
    static let changed = "RollTag's sharing settings or connected disks changed while this request was running. Try again."
    static let busy = "RollTag is running but did not finish this query in time (query too large, or RollTag is busy). Narrow it (one warehouse or folder, a date range, fewer words) or try again in a moment."
}
