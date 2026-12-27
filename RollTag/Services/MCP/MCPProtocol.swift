import Foundation

/// MCP (JSON-RPC 2.0) message handling for the stdio bridge. Transport-free so it can be tested directly:
/// one input line in, at most one output line out. Tool calls go to `forward`.
struct MCPProtocolHandler {
    static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let latestVersion = "2025-06-18"

    var serverVersion: String
    var forward: (_ tool: String, _ arguments: [String: Any]) -> [String: Any]

    func handle(line: Data) -> Data? {
        guard let parsed = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
            return Self.failure(id: NSNull(), code: -32700, message: "Parse error")
        }
        guard let message = parsed as? [String: Any] else {
            return Self.failure(id: NSNull(), code: -32600, message: "Invalid Request: expected a single JSON-RPC object")
        }
        let id = message["id"]
        guard let method = message["method"] as? String else {
            // A response to something we never asked: ignore it.
            if message["result"] != nil || message["error"] != nil { return nil }
            return Self.failure(id: id ?? NSNull(), code: -32600, message: "Invalid Request")
        }
        // Notifications (no id) never get an answer, whatever they say.
        guard let id else { return nil }
        guard id is String || id is NSNumber else {
            return Self.failure(id: NSNull(), code: -32600, message: "Invalid Request: bad id")
        }
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.supportedVersions.contains(requested) ? requested : Self.latestVersion
            return Self.success(id: id, result: [
                "protocolVersion": version,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "rolltag", "title": "RollTag", "version": serverVersion],
                "instructions": "Read-only access to the user's RollTag photo and video library (tags, search, duplicates, retouch candidates, stored thumbnails). RollTag.app must be open with Settings → AI 連線 (MCP) turned on. Start with list_warehouses; use list_tags to learn the tag vocabulary before filtering by tag.",
            ])
        case "ping":
            return Self.success(id: id, result: [String: Any]())
        case "tools/list":
            return Self.success(id: id, result: ["tools": MCPToolDefinitions.all])
        case "tools/call":
            guard let name = params["name"] as? String, MCPTools.names.contains(name) else {
                return Self.failure(id: id, code: -32602, message: "Unknown tool: \(params["name"] as? String ?? "(missing name)")")
            }
            let rawArguments = params["arguments"]
            var arguments: [String: Any] = [:]
            if let dictionary = rawArguments as? [String: Any] {
                arguments = dictionary
            } else if let rawArguments, !(rawArguments is NSNull) {
                return Self.failure(id: id, code: -32602, message: "Invalid params: arguments must be an object")
            }
            return Self.success(id: id, result: forward(name, arguments))
        default:
            return Self.failure(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    static func success(id: Any, result: [String: Any]) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func failure(id: Any, code: Int, message: String) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private static func encode(_ object: [String: Any]) -> Data {
        // JSONSerialization escapes newlines inside strings, so the output is always one line.
        (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]))
            ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#.utf8)
    }
}

enum MCPToolDefinitions {
    static var all: [[String: Any]] {
        let warehouse = text("Warehouse id or name from list_warehouses. Omit for all visible warehouses.")
        let folder = text("Folder path relative to the warehouse root, e.g. \"2026/Hokkaido\". Includes subfolders.")
        let offset = whole("How many results to skip.")
        let ids: (Int) -> [String: Any] = { max in
            ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": max, "description": "Media ids from other RollTag tools."]
        }
        return [
            tool(
                "list_warehouses", "List warehouses",
                "List the RollTag warehouses (media libraries) the user has shared and that are connected right now, with file counts.",
                [:]
            ),
            tool(
                "list_tags", "List tags",
                "List the tags in use with how many files carry each one. Each tag has its stored id (e.g. \"nature/ocean\") and Traditional Chinese and English display names; any of them works as a tag filter in search_media.",
                ["warehouse": warehouse, "folder": folder, "limit": whole("Default 200, max 1000."), "offset": offset]
            ),
            tool(
                "search_media", "Search photos and videos",
                "Search photos, videos and audio by free text (tags, AI-written descriptions, file name, path, notes, year; Chinese and English keywords are cross-matched like in the app), tags, kind, capture date and folder. Returns a page of items plus the total count.",
                [
                    "query": text("Free text. Up to 16 words separated by spaces or commas; an item matches if any word matches."),
                    "tags_all": ["type": "array", "items": ["type": "string"], "description": "Item must have every one of these tags. Stored id, zh-Hant name, English name, or a category."],
                    "tags_any": ["type": "array", "items": ["type": "string"], "description": "Item must have at least one of these tags."],
                    "kind": choice(["video", "photo", "audio"], "Only this kind of media."),
                    "from": text("Captured on or after this camera-clock date: 2026-10-01 or 2026-10-01T09:00:00."),
                    "to": text("Captured on or before this camera-clock date (a bare date includes the whole day)."),
                    "warehouse": warehouse,
                    "folder": folder,
                    "status": choice(["available", "missing", "all"], "Default available. missing = RollTag remembers the file but can no longer find it."),
                    "sort": choice(["relevance", "filename", "captured_at", "modified", "duration", "size", "kind"], "Default relevance with a query, otherwise captured_at."),
                    "order": choice(["asc", "desc"], "Sort direction."),
                    "limit": whole("Default 50, max 200."),
                    "offset": offset,
                ]
            ),
            tool(
                "get_media", "Get media details",
                "Details for up to 50 items: kind, capture time, duration, dimensions, size, tags with their source (user, path, ai), an AI-written description, in Chinese and usually also in English, with the model that wrote it (if there is one; it can be wrong), notes and path relative to the warehouse. GPS is included only if the user turned on location sharing.",
                ["ids": ids(50)],
                required: ["ids"]
            ),
            tool(
                "get_thumbnails", "Get thumbnails",
                "Small JPEG previews (about 480 px) for up to 12 items, so you can look at them. Only thumbnails RollTag has already stored are available; originals are never served.",
                ["ids": ids(12)],
                required: ["ids"]
            ),
            tool(
                "list_duplicates", "List duplicate groups",
                "Unresolved groups of files with identical content, as in RollTag's Duplicates view. This only reports them; nothing can be deleted or resolved through this server.",
                ["warehouse": warehouse, "folder": folder, "limit": whole("Groups per page. Default 20, max 100."), "offset": offset]
            ),
            tool(
                "find_retouches", "Find retouched copies",
                "Candidate pairs of an original photo and a later edited export of it, as in RollTag's Retouch review view. Pairs the user already confirmed or declined are not listed. These are guesses for the user to check.",
                ["warehouse": warehouse, "folder": folder, "limit": whole("Pairs per page. Default 20, max 100."), "offset": offset]
            ),
        ]
    }

    private static func tool(
        _ name: String, _ title: String, _ description: String,
        _ properties: [String: Any], required: [String] = []
    ) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return [
            "name": name,
            "title": title,
            "description": description,
            "inputSchema": schema,
            "annotations": [
                "title": title,
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ]
    }

    private static func text(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    private static func whole(_ description: String) -> [String: Any] {
        ["type": "integer", "description": description]
    }

    private static func choice(_ values: [String], _ description: String) -> [String: Any] {
        ["type": "string", "enum": values, "description": description]
    }
}
