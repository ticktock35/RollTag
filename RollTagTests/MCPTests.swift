import CryptoKit
import XCTest
@testable import RollTag

// MARK: - Protocol (no app, no socket)

final class MCPProtocolTests: XCTestCase {
    private func handler(
        _ forward: @escaping (String, [String: Any]) -> [String: Any] = { _, _ in ["content": [], "isError": false] }
    ) -> MCPProtocolHandler {
        MCPProtocolHandler(serverVersion: "9.9", forward: forward)
    }

    private func send(_ json: String, to target: MCPProtocolHandler? = nil) -> [String: Any]? {
        guard let data = (target ?? handler()).handle(line: Data(json.utf8)) else { return nil }
        XCTAssertFalse(data.contains(0x0A), "a response must be a single line")
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func errorCode(_ response: [String: Any]?) -> Int? {
        (response?["error"] as? [String: Any])?["code"] as? Int
    }

    func testInitializeEchoesASupportedVersion() {
        for version in MCPProtocolHandler.supportedVersions {
            let response = send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(version)"}}"#)
            let result = response?["result"] as? [String: Any]
            XCTAssertEqual(result?["protocolVersion"] as? String, version)
            XCTAssertNotNil((result?["capabilities"] as? [String: Any])?["tools"])
            XCTAssertEqual((result?["serverInfo"] as? [String: Any])?["name"] as? String, "rolltag")
        }
    }

    func testInitializeFallsBackForUnknownVersion() {
        let response = send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        XCTAssertEqual((response?["result"] as? [String: Any])?["protocolVersion"] as? String, MCPProtocolHandler.latestVersion)
    }

    func testNotificationsGetNoAnswer() {
        XCTAssertNil(send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNil(send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#))
        XCTAssertNil(send(#"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"search_media"}}"#, to: handler { _, _ in
            XCTFail("a notification must not run a tool")
            return [:]
        }))
    }

    func testPingKeepsStringAndNumberIDs() {
        XCTAssertEqual(send(#"{"jsonrpc":"2.0","id":"abc","method":"ping"}"#)?["id"] as? String, "abc")
        XCTAssertEqual(send(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#)?["id"] as? Int, 7)
    }

    func testToolsListIsTheSevenReadOnlyTools() {
        let response = send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools = (response?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, MCPTools.names)
        XCTAssertEqual(tools.count, 7)
        for tool in tools {
            let annotations = tool["annotations"] as? [String: Any]
            XCTAssertEqual(annotations?["readOnlyHint"] as? Bool, true)
            XCTAssertEqual(annotations?["destructiveHint"] as? Bool, false)
            XCTAssertEqual((tool["inputSchema"] as? [String: Any])?["type"] as? String, "object")
        }
    }

    func testToolCallIsForwarded() {
        var seen: (String, [String: Any])?
        let target = handler { name, arguments in
            seen = (name, arguments)
            return ["content": [["type": "text", "text": "line one\nline two"]], "isError": false]
        }
        let response = send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_media","arguments":{"query":"海"}}}"#, to: target)
        XCTAssertEqual(seen?.0, "search_media")
        XCTAssertEqual(seen?.1["query"] as? String, "海")
        XCTAssertEqual((response?["result"] as? [String: Any])?["isError"] as? Bool, false)
    }

    func testBadInput() {
        XCTAssertEqual(errorCode(send("not json")), -32700)
        XCTAssertEqual(errorCode(send("[1,2]")), -32600)
        XCTAssertEqual(errorCode(send(#""text""#)), -32600)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"2.0","id":1}"#)), -32600)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"2.0","id":{},"method":"ping"}"#)), -32600)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"2.0","id":1,"method":"resources/write"}"#)), -32601)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delete_media"}}"#)), -32602)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_tags","arguments":[1]}}"#)), -32602)
        XCTAssertNil(send(#"{"jsonrpc":"2.0","id":1,"result":{}}"#))
    }

    func testStdioLoopHandlesSplitMalformedAndOversizedLines() throws {
        let input = Pipe(), output = Pipe()
        let target = handler()
        let done = expectation(description: "loop ends at EOF")
        let readFD = input.fileHandleForReading.fileDescriptor
        let writeFD = output.fileHandleForWriting.fileDescriptor
        DispatchQueue.global().async {
            MCPBridge.serve(input: readFD, output: writeFD, handler: target)
            try? output.fileHandleForWriting.close()
            done.fulfill()
        }
        let collected = expectation(description: "output read")
        var received = Data()
        DispatchQueue.global().async {
            received = output.fileHandleForReading.readDataToEndOfFile()
            collected.fulfill()
        }
        let writer = input.fileHandleForWriting
        try writer.write(contentsOf: Data(#"{"jsonrpc":"2.0","id":1,"me"#.utf8))
        try writer.write(contentsOf: Data("thod\":\"ping\"}\n\ngarbage\n".utf8))
        try writer.write(contentsOf: Data(repeating: UInt8(ascii: "x"), count: MCPBridge.maxLineBytes + 200_000))
        try writer.write(contentsOf: Data("\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\r\n".utf8))
        try writer.close()
        wait(for: [done, collected], timeout: 20)

        let lines = received.split(separator: 0x0A).map {
            try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0]?["id"] as? Int, 1)
        XCTAssertEqual(errorCode(lines[1] ?? nil), -32700)
        XCTAssertEqual(errorCode(lines[2] ?? nil), -32600)
        XCTAssertEqual(lines[3]?["id"] as? Int, 2)
    }

    func testOnlyTheFlagSelectsBridgeMode() {
        XCTAssertTrue(MCPBridge.isRequested(arguments: ["/x/RollTag", "--mcp"]))
        XCTAssertFalse(MCPBridge.isRequested(arguments: ["/x/RollTag"]))
        XCTAssertFalse(MCPBridge.isRequested(arguments: ["--mcp"]))
    }

    func testSetupSnippets() throws {
        let path = "/Applications/Roll Tag's.app/Contents/MacOS/RollTag"
        XCTAssertEqual(
            MCPSetup.claudeCodeCommand(executablePath: path),
            #"claude mcp add --scope user rolltag -- '/Applications/Roll Tag'\''s.app/Contents/MacOS/RollTag' --mcp"#
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(MCPSetup.claudeDesktopJSON(executablePath: path).utf8)
        ) as? [String: Any])
        let server = try XCTUnwrap((json["mcpServers"] as? [String: Any])?["rolltag"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, path)
        XCTAssertEqual(server["args"] as? [String], ["--mcp"])
    }
}

// MARK: - Preference

final class MCPPreferenceTests: XCTestCase {
    func testEverythingIsOffByDefault() {
        let file = PreferenceFile.empty
        XCTAssertFalse(file.mcp.enabled)
        XCTAssertFalse(file.mcp.shareGPS)
        XCTAssertTrue(file.mcp.allowedWarehouseIDs.isEmpty)
    }

    func testOldConfigDecodesAsOffAndStaysWithoutTheKey() throws {
        let old = Data(#"{"version":1,"warehouses":[]}"#.utf8)
        let file = try JSONDecoder().decode(PreferenceFile.self, from: old)
        XCTAssertEqual(file.mcp, .empty)
        let encoded = String(decoding: try JSONEncoder().encode(file), as: UTF8.self)
        XCTAssertFalse(encoded.contains("mcp"))
    }

    func testRoundTripAndPartialValues() throws {
        var file = PreferenceFile.empty
        file.mcp = MCPPreference(enabled: true, allowedWarehouseIDs: [UUID()], shareGPS: true)
        let decoded = try JSONDecoder().decode(PreferenceFile.self, from: JSONEncoder().encode(file))
        XCTAssertEqual(decoded.mcp, file.mcp)
        let partial = try JSONDecoder().decode(PreferenceFile.self, from: Data(#"{"mcp":{"enabled":true}}"#.utf8))
        XCTAssertTrue(partial.mcp.enabled)
        XCTAssertFalse(partial.mcp.shareGPS)
        XCTAssertTrue(partial.mcp.allowedWarehouseIDs.isEmpty)
        let broken = try JSONDecoder().decode(PreferenceFile.self, from: Data(#"{"mcp":"yes"}"#.utf8))
        XCTAssertEqual(broken.mcp, .empty)
    }

    func testBridgeExplainsDisabledVersusNotRunningWithoutWriting() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("MCPPref-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PreferenceStore(homeDirectory: home)
        XCTAssertEqual(MCPBridge.unreachableMessage(store: store), MCPMessages.disabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path), "reading must not create the config")
        var file = PreferenceFile.empty
        file.mcp.enabled = true
        try store.save(file)
        XCTAssertEqual(MCPBridge.unreachableMessage(store: store), MCPMessages.notRunning)
    }
}

// MARK: - Shared fixture: two real temp warehouses loaded into an AppModel

@MainActor
class MCPWarehouseTestCase: XCTestCase {
    var temp: URL!
    var rootA: URL!
    var rootB: URL!
    let whA = UUID()
    let whB = UUID()
    var model: AppModel!

    let sea = UUID(), seaCopy = UUID(), clip = UUID(), song = UUID(), gone = UUID()
    let original = UUID(), edited = UUID()
    let secret = UUID()

    override func setUp() async throws {
        // Short on purpose: the socket tests bind inside it and sun_path holds ~104 bytes.
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("rtmcp-\(UUID().uuidString.prefix(8))")
        rootA = temp.appendingPathComponent("A")
        rootB = temp.appendingPathComponent("B")
        for url in [rootA!, rootB!, temp.appendingPathComponent("home")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let dbA = try WarehouseDatabase(rootURL: rootA, warehouseID: whA)
        try dbA.insert(snap(sea, "trip/sea.jpg", hash: "same", captured: 0, local: "2026-10-01T09:00:00",
                            tags: [.user(category: "nature", value: "ocean"),
                                   TagAssignment.path(category: "custom", value: "otaru"),
                                   TagAssignment.ai(category: "custom", value: "hokkaido coast"),
                                   TagAssignment.path(category: "place", value: "city"),
                                   TagAssignment.user(category: "custom", value: "clubmed")],
                            gps: (43.19, 141.0)))
        try dbA.insert(snap(seaCopy, "backup/sea.jpg", hash: "same", captured: 0, local: "2026-10-01T09:00:00"))
        try dbA.insert(snap(clip, "trip/day2/clip.mov", captured: 86_400 * 10, local: "2026-10-11T10:00:00",
                            tags: [TagAssignment.ai(category: "custom", value: "chair"),
                                   TagAssignment.ai(category: "urban", value: "street")], duration: 12.34))
        try dbA.insert(snap(song, "audio/song.mp3", captured: nil))
        try dbA.insert(snap(gone, "trip/gone.jpg", status: .missing, captured: 5))
        try dbA.insert(snap(original, "phone/IMG_1.HEIC", phash: "0000000000000000", captured: 86_400 * 20,
                            gps: (25.03, 121.56)))
        try dbA.insert(snap(edited, "phone/IMG_1_edit.jpg", phash: "0000000000000000", captured: 86_400 * 25))
        try dbA.refreshDuplicateGroups(hashes: [])
        dbA.close()

        let dbB = try WarehouseDatabase(rootURL: rootB, warehouseID: whB)
        try dbB.insert(snap(secret, "private/secret.jpg", captured: 0,
                            tags: [.user(category: "custom", value: "topsecret")]))
        dbB.close()

        model = AppModel(
            store: PreferenceStore(homeDirectory: temp.appendingPathComponent("home")),
            catalog: TagCatalogLoader.load(),
            mcp: MCPController(socketPath: temp.appendingPathComponent("s/t.sock").path)
        )
        var preference = PreferenceFile.empty
        preference.warehouses = [
            WarehousePreference(id: whA, name: "Travel", path: rootA.path, bookmark: nil),
            WarehousePreference(id: whB, name: "Private", path: rootB.path, bookmark: nil),
        ]
        preference.mcp = MCPPreference(enabled: true, allowedWarehouseIDs: [whA], shareGPS: false)
        model.preference = preference
        model.refreshOnlineState()
        model.reloadFootage()
    }

    override func tearDown() async throws {
        model?.mcp.stop()
        model = nil
        try? FileManager.default.removeItem(at: temp)
    }

    func snap(
        _ id: UUID, _ path: String, hash: String? = nil, phash: String? = nil, status: FootageStatus = .available,
        captured: Double?, local: String? = nil, tags: [TagAssignment] = [], duration: Double? = nil,
        gps: (Double, Double)? = nil
    ) -> FootageSnapshot {
        FootageSnapshot(
            id: id, relativePath: path, filename: (path as NSString).lastPathComponent, size: 3, mtime: 1,
            contentHash: hash ?? "h-\(path)", phash: phash, status: status, tags: tags, userNotes: "", parentID: nil,
            duration: duration, width: 4000, height: 3000,
            capturedAt: captured.map { Date(timeIntervalSince1970: 1_790_000_000 + $0) },
            needsReanalysis: false, capturedAtLocal: local, capturedAtHasTimeZone: true,
            latitude: gps?.0, longitude: gps?.1, gpsSource: gps == nil ? nil : .header
        )
    }

    func call(_ tool: String, _ arguments: [String: Any] = [:]) -> MCPToolResult {
        MCPTools.call(tool, arguments: arguments, snapshot: model.mcpSnapshot())
    }

    func object(_ tool: String, _ arguments: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let result = call(tool, arguments)
        XCTAssertFalse(result.isError, text(result), file: file, line: line)
        let data = Data(text(result).utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
    }

    func text(_ result: MCPToolResult) -> String {
        result.content.first?["text"] as? String ?? ""
    }

    func itemIDs(_ object: [String: Any]) -> Set<String> {
        Set((object["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
    }

    func writeThumbnail(root: URL, id: UUID) throws -> URL {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(ThumbnailService.jpegData(from: image, maxEdge: 8))
        let url = ThumbnailService.thumbnailFileURL(warehouseRoot: root, footageID: id)
        try data.write(to: url)
        return url
    }
}

// MARK: - Tools

@MainActor
final class MCPToolTests: MCPWarehouseTestCase {
    func testListWarehousesShowsOnlyAllowedOnes() throws {
        let result = try object("list_warehouses")
        let rows = try XCTUnwrap(result["warehouses"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["name"] as? String }, ["Travel"])
        let counts = try XCTUnwrap(rows[0]["counts"] as? [String: Int])
        XCTAssertEqual(counts["available"], 6)
        XCTAssertEqual(counts["missing"], 1)
        XCTAssertEqual(counts["videos"], 1)
        XCTAssertEqual(counts["audio"], 1)
        XCTAssertFalse(text(call("list_warehouses")).contains(rootA.path), "no absolute paths")
    }

    func testListTagsHasStoredIDsAndBothNames() throws {
        let result = try object("list_tags")
        let tags = try XCTUnwrap(result["tags"] as? [[String: Any]])
        let ocean = try XCTUnwrap(tags.first { $0["tag"] as? String == "nature/ocean" })
        XCTAssertEqual(ocean["name_zh_hant"] as? String, "海")
        XCTAssertEqual(ocean["name_en"] as? String, "Ocean")
        XCTAssertEqual(ocean["count"] as? Int, 1)
        XCTAssertNil(tags.first { $0["value"] as? String == "topsecret" })
        let folder = try object("list_tags", ["folder": "trip/day2"])
        XCTAssertEqual(Set((folder["tags"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String }), ["urban/street"])
    }

    func testSearchByTagInAnySpelling() throws {
        for spelling in ["nature/ocean", "ocean", "海", "Ocean", "自然/海", "自然"] {
            XCTAssertEqual(itemIDs(try object("search_media", ["tags_all": [spelling]])), [sea.uuidString], spelling)
        }
        XCTAssertEqual(itemIDs(try object("search_media", ["tags_any": ["海", "街道", "urban/street"]])), [sea.uuidString, clip.uuidString])
        XCTAssertEqual(try object("search_media", ["tags_all": ["海", "urban/street"]])["total"] as? Int, 0)
    }

    func testSearchFreeTextKindFolderStatus() throws {
        XCTAssertEqual(itemIDs(try object("search_media", ["query": "clubmed"])), [sea.uuidString])
        XCTAssertEqual(itemIDs(try object("search_media", ["kind": "video"])), [clip.uuidString])
        XCTAssertEqual(itemIDs(try object("search_media", ["kind": "audio"])), [song.uuidString])
        XCTAssertEqual(itemIDs(try object("search_media", ["folder": "trip"])), [sea.uuidString, clip.uuidString])
        XCTAssertEqual(itemIDs(try object("search_media", ["status": "missing"])), [gone.uuidString])
        XCTAssertEqual(try object("search_media", ["status": "all"])["total"] as? Int, 7)
    }

    func testSearchDateRangeUsesCameraClock() throws {
        XCTAssertEqual(itemIDs(try object("search_media", ["from": "2026-10-11", "to": "2026-10-11", "folder": "trip"])), [clip.uuidString])
        XCTAssertEqual(itemIDs(try object("search_media", ["from": "2026-10-01T08:00:00", "to": "2026-10-01T09:00:00"])), [sea.uuidString, seaCopy.uuidString])
    }

    func testSearchSortLimitOffsetAndTotal() throws {
        let first = try object("search_media", ["sort": "filename", "order": "asc", "limit": 2])
        XCTAssertEqual(first["total"] as? Int, 6)
        XCTAssertEqual(first["returned"] as? Int, 2)
        var seen = itemIDs(first)
        seen.formUnion(itemIDs(try object("search_media", ["sort": "filename", "order": "asc", "limit": 2, "offset": 2])))
        seen.formUnion(itemIDs(try object("search_media", ["sort": "filename", "order": "asc", "limit": 2, "offset": 4])))
        XCTAssertEqual(seen.count, 6)
        XCTAssertEqual(try object("search_media", ["offset": 999])["returned"] as? Int, 0)
    }

    func testSearchIgnoresTheAppsUIState() throws {
        model.searchText = "nothing matches this"
        model.sidebarSelection = .collection(.missing)
        model.workFolders = [FolderRef(warehouseID: whA, relativePath: "audio")]
        XCTAssertEqual(try object("search_media")["total"] as? Int, 6)
        XCTAssertEqual(model.searchText, "nothing matches this")
        XCTAssertEqual(model.sidebarSelection, .collection(.missing))
    }

    func testLimitIsCapped() throws {
        var runtime = try XCTUnwrap(model.mcpSnapshot().warehouses.first)
        let template = try XCTUnwrap(runtime.footageByID[song])
        runtime = runtime.updating(footage: (0..<400).map { index in
            var copy = template
            copy.id = UUID()
            copy.filename = "f\(index).mp3"
            return copy
        })
        var snapshot = model.mcpSnapshot()
        snapshot.warehouses = [runtime]
        let result = MCPTools.call("search_media", arguments: ["limit": 100_000], snapshot: snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text(result).utf8)) as? [String: Any])
        XCTAssertEqual(json["total"] as? Int, 400)
        XCTAssertEqual(json["returned"] as? Int, MCPTools.searchMaxLimit)
    }

    func testInvalidArgumentsAreToolErrors() {
        XCTAssertTrue(call("search_media", ["limit": "ten"]).isError)
        XCTAssertTrue(call("search_media", ["offset": -1]).isError)
        XCTAssertTrue(call("search_media", ["limit": 1.5]).isError)
        XCTAssertTrue(call("search_media", ["kind": "pdf"]).isError)
        XCTAssertTrue(call("search_media", ["from": "yesterday"]).isError)
        XCTAssertTrue(call("search_media", ["sort": "luck"]).isError)
        XCTAssertTrue(call("search_media", ["tags_all": "ocean"]).isError)
        XCTAssertTrue(call("get_media", [:]).isError)
        XCTAssertTrue(call("get_thumbnails", ["ids": (0..<13).map { _ in UUID().uuidString }]).isError)
        XCTAssertTrue(call("drop_everything").isError)
    }

    func testGetMedia() throws {
        let result = try object("get_media", ["ids": [clip.uuidString, "not-a-uuid"]])
        let item = try XCTUnwrap((result["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["relative_path"] as? String, "trip/day2/clip.mov")
        XCTAssertEqual(item["duration_seconds"] as? Double, 12.3)
        XCTAssertEqual(item["width"] as? Int, 4000)
        XCTAssertEqual(item["captured_at_local"] as? String, "2026-10-11T10:00:00")
        let tags = try XCTUnwrap(item["tags"] as? [[String: Any]])
        XCTAssertEqual(Set(tags.compactMap { $0["source"] as? String }), ["ai"])
        XCTAssertEqual(result["not_found"] as? [String], ["not-a-uuid"])
    }

    func testThumbnailsComeFromStoredFilesOnly() throws {
        let stored = try writeThumbnail(root: rootA, id: sea)
        let before = try Data(contentsOf: stored)
        let result = call("get_thumbnails", ["ids": [sea.uuidString, clip.uuidString]])
        XCTAssertFalse(result.isError)
        let images = result.content.filter { $0["type"] as? String == "image" }
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images[0]["mimeType"] as? String, "image/jpeg")
        let data = try XCTUnwrap((images[0]["data"] as? String).flatMap { Data(base64Encoded: $0) })
        XCTAssertNotNil(NSImage(data: data))
        XCTAssertTrue(text(result).contains("no_thumbnail"))
        XCTAssertTrue(text(result).contains(clip.uuidString))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThumbnailService.thumbnailFileURL(warehouseRoot: rootA, footageID: clip).path), "must not generate")
        XCTAssertEqual(try Data(contentsOf: stored), before)
    }

    func testThumbnailSymlinkToAnotherFileIsNotServed() throws {
        let outside = temp.appendingPathComponent("outside.jpg")
        let real = try writeThumbnail(root: rootA, id: sea)
        try FileManager.default.moveItem(at: real, to: outside)
        try FileManager.default.createSymbolicLink(at: real, withDestinationURL: outside)
        XCTAssertNil(MCPTools.storedThumbnail(root: rootA, id: sea))
    }

    func testJPEGMetadataIsStripped() {
        let exif: [UInt8] = [0xFF, 0xE1, 0x00, 0x06, 0x47, 0x50, 0x53, 0x21]
        let keep: [UInt8] = [0xFF, 0xDB, 0x00, 0x03, 0x01]
        let scan: [UInt8] = [0xFF, 0xDA, 0x00, 0x02, 0x11, 0xFF, 0xD9]
        let input = Data([0xFF, 0xD8] + exif + keep + scan)
        XCTAssertEqual(MCPTools.strippingJPEGMetadata(input), Data([0xFF, 0xD8] + keep + scan))
        XCTAssertNil(MCPTools.strippingJPEGMetadata(Data("not a jpeg".utf8)))
    }

    func testListDuplicates() throws {
        let result = try object("list_duplicates")
        XCTAssertEqual(result["total"] as? Int, 1)
        let group = try XCTUnwrap((result["groups"] as? [[String: Any]])?.first)
        let members = try XCTUnwrap(group["members"] as? [[String: Any]])
        XCTAssertEqual(Set(members.compactMap { $0["id"] as? String }), [sea.uuidString, seaCopy.uuidString])
        XCTAssertEqual(try object("list_duplicates", ["folder": "audio"])["total"] as? Int, 0)
        XCTAssertEqual(try object("list_duplicates", ["folder": "backup"])["total"] as? Int, 1)
        XCTAssertEqual((try object("list_duplicates", ["offset": 1])["groups"] as? [Any])?.count, 0)
    }

    func testResolvedDuplicateGroupsAreNotListed() throws {
        let db = try WarehouseDatabase(rootURL: rootA, warehouseID: whA)
        let group = try XCTUnwrap(db.duplicateGroups().first)
        try db.setResolution(groupID: group.id, resolution: .keepSeparate)
        db.close()
        model.reloadFootage()
        XCTAssertEqual(try object("list_duplicates")["total"] as? Int, 0)
    }

    func testFindRetouchesMatchesTheApp() throws {
        let expected = RetouchIndex.resolve(warehouses: model.mcpSnapshot().warehouses, scopes: [])
        XCTAssertEqual(expected.map(\.edited.id), [edited])
        let result = try object("find_retouches")
        let pair = try XCTUnwrap((result["pairs"] as? [[String: Any]])?.first)
        XCTAssertEqual((pair["original"] as? [String: Any])?["id"] as? String, original.uuidString)
        XCTAssertEqual((pair["retouch"] as? [String: Any])?["id"] as? String, edited.uuidString)
    }

    func testDeclinedRetouchesAreNotListed() throws {
        try RetouchStore.save([edited], root: rootA)
        model.reloadFootage()
        XCTAssertEqual(try object("find_retouches")["total"] as? Int, 0)
    }
}

// MARK: - Permissions

@MainActor
final class MCPGatingTests: MCPWarehouseTestCase {
    private func allResults(_ extra: [String: Any] = [:]) -> String {
        let ids = [sea, seaCopy, clip, song, gone, original, edited, secret].map(\.uuidString)
        var combined = ""
        for tool in MCPTools.names {
            var arguments = extra
            if tool == "get_media" || tool == "get_thumbnails" { arguments["ids"] = ids }
            if tool == "search_media" { arguments["status"] = "all" }
            combined += call(tool, arguments).content.map { MCPJSON.string($0) }.joined()
        }
        return combined
    }

    private func assertWarehouseAInvisible(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual((try object("list_warehouses")["warehouses"] as? [Any])?.count, 0, file: file, line: line)
        XCTAssertEqual(try object("search_media", ["status": "all"])["total"] as? Int, 0, file: file, line: line)
        XCTAssertEqual(try object("list_tags")["total"] as? Int, 0, file: file, line: line)
        XCTAssertEqual(try object("list_duplicates")["total"] as? Int, 0, file: file, line: line)
        XCTAssertEqual(try object("find_retouches")["total"] as? Int, 0, file: file, line: line)
        XCTAssertEqual((try object("get_media", ["ids": [sea.uuidString]])["items"] as? [Any])?.count, 0, file: file, line: line)
        let thumbs = call("get_thumbnails", ["ids": [sea.uuidString]])
        XCTAssertFalse(thumbs.content.contains { $0["type"] as? String == "image" }, file: file, line: line)
        XCTAssertTrue(call("search_media", ["warehouse": "Travel"]).isError, file: file, line: line)
    }

    func testMasterSwitchOffRefusesEveryTool() {
        model.updateMCPEnabled(false)
        for tool in MCPTools.names {
            let result = call(tool, ["ids": [sea.uuidString]])
            XCTAssertTrue(result.isError, tool)
            XCTAssertEqual(text(result), MCPMessages.disabled, tool)
        }
    }

    func testDisallowedWarehouseIsInvisibleEvenByGuessedID() throws {
        _ = try writeThumbnail(root: rootB, id: secret)
        let everything = allResults()
        XCTAssertFalse(everything.contains("topsecret"))
        XCTAssertFalse(everything.contains("secret.jpg"))
        XCTAssertFalse(everything.contains("Private"))
        XCTAssertFalse(everything.contains("\"type\":\"image\""))
        XCTAssertTrue(call("search_media", ["warehouse": whB.uuidString]).isError)
        XCTAssertTrue(call("list_tags", ["warehouse": "Private"]).isError)
        let media = try object("get_media", ["ids": [secret.uuidString]])
        XCTAssertEqual(media["not_found"] as? [String], [secret.uuidString])
    }

    func testAllowingAndRevokingTakesEffectImmediately() throws {
        model.updateMCPAllowed(true, warehouseID: whB)
        XCTAssertEqual(try object("search_media", ["query": "topsecret"])["total"] as? Int, 1)
        model.updateMCPAllowed(false, warehouseID: whB)
        XCTAssertEqual(try object("search_media", ["query": "topsecret"])["total"] as? Int, 0)
        model.updateMCPAllowed(false, warehouseID: whA)
        try assertWarehouseAInvisible()
    }

    func testOfflineWarehouseIsInvisible() throws {
        _ = try writeThumbnail(root: rootA, id: sea)
        try FileManager.default.moveItem(at: rootA, to: temp.appendingPathComponent("unplugged"))
        // Before RollTag has even noticed the unmount.
        try assertWarehouseAInvisible()
        model.refreshOnlineState()
        try assertWarehouseAInvisible()
    }

    func testEjectedWarehouseIsInvisible() async throws {
        _ = try writeThumbnail(root: rootA, id: sea)
        await model.releaseWarehouse(whA)
        XCTAssertTrue(model.isManuallyEjected(whA))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootA.path))
        try assertWarehouseAInvisible()
        ThumbnailWriteGate.shared.unblock(root: rootA)
    }

    func testChangingTheFolderRevokesTheAllow() {
        let other = temp.appendingPathComponent("other")
        try? FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        model.updateWarehouse(id: whA, name: nil, path: other.path)
        XCTAssertFalse(model.preference.mcp.allowedWarehouseIDs.contains(whA))
    }

    func testRemovingAWarehouseRevokesTheAllow() {
        model.removeWarehouse(id: whA)
        XCTAssertFalse(model.preference.mcp.allowedWarehouseIDs.contains(whA))
    }

    func testSettingsArePersistedInTheStore() throws {
        model.updateMCPShareGPS(true)
        let saved = try PreferenceStore(homeDirectory: temp.appendingPathComponent("home")).load()
        XCTAssertTrue(saved.mcp.shareGPS)
        XCTAssertTrue(saved.mcp.enabled)
        XCTAssertEqual(saved.mcp.allowedWarehouseIDs, [whA])
    }

    func testGPSOffLeaksNoCoordinatesOrGeocodedTags() throws {
        let everything = allResults()
        for needle in ["43.19", "141", "25.03", "121.56", "latitude", "longitude", "otaru", "hokkaido coast", "place/city", "header"] {
            XCTAssertFalse(everything.contains(needle), needle)
        }
        // What the user typed and catalog tags are still there.
        XCTAssertTrue(everything.contains("clubmed"))
        XCTAssertTrue(everything.contains("urban/street"))
    }

    func testGPSOffTagsCannotBeProbedThroughSearch() throws {
        for query in ["otaru", "hokkaido"] {
            XCTAssertEqual(try object("search_media", ["query": query])["total"] as? Int, 0, query)
        }
        XCTAssertEqual(try object("search_media", ["tags_any": ["custom/otaru", "place/city"]])["total"] as? Int, 0)
    }

    func testGPSOffDoesNotPairUTCWithTheCameraClock() throws {
        let item = try XCTUnwrap((try object("get_media", ["ids": [sea.uuidString]])["items"] as? [[String: Any]])?.first)
        XCTAssertNotNil(item["captured_at_local"])
        XCTAssertNil(item["captured_at"])
    }

    func testGPSOnSharesCoordinatesAndTags() throws {
        model.updateMCPShareGPS(true)
        let item = try XCTUnwrap((try object("get_media", ["ids": [sea.uuidString]])["items"] as? [[String: Any]])?.first)
        let gps = try XCTUnwrap(item["gps"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(gps["latitude"] as? Double), 43.19, accuracy: 0.0001)
        XCTAssertEqual(try object("search_media", ["query": "otaru"])["total"] as? Int, 1)
    }
}

// MARK: - No writes

@MainActor
final class MCPNoWritesTests: MCPWarehouseTestCase {
    private func fingerprint() throws -> [String: String] {
        var result: [String: String] = [:]
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: temp.path))
        for case let path as String in enumerator {
            let url = temp.appendingPathComponent(path)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            if attributes[.type] as? FileAttributeType == .typeRegular {
                let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
                result[path] = "\(modified) \(digest)"
            } else {
                result[path] = "\(modified)"
            }
        }
        return result
    }

    func testNoToolChangesAnyFileDatabaseOrPreference() throws {
        _ = try writeThumbnail(root: rootA, id: sea)
        model.persistPreference()
        let before = try fingerprint()
        let preference = model.preference
        for shareGPS in [false, true] {
            var snapshot = model.mcpSnapshot()
            snapshot.shareGPS = shareGPS
            for tool in MCPTools.names {
                let ids = [sea.uuidString, clip.uuidString, gone.uuidString, secret.uuidString]
                let result = MCPTools.call(tool, arguments: ["ids": ids], snapshot: snapshot)
                XCTAssertFalse(result.isError, tool)
            }
        }
        XCTAssertEqual(try fingerprint(), before)
        XCTAssertEqual(model.preference, preference)
    }
}

// MARK: - Integration: AppModel + real Unix socket + bridge protocol handler

@MainActor
final class MCPSocketIntegrationTests: MCPWarehouseTestCase {
    private var socketPath: String { temp.appendingPathComponent("s/t.sock").path }

    /// A tools/call line through the bridge's protocol handler and the socket client, off the main thread.
    private func bridgeCall(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> (text: String, isError: Bool) {
        let path = socketPath
        let line = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments],
        ])
        let output = await Task.detached {
            MCPProtocolHandler(serverVersion: "test") { name, args in
                MCPSocketClient.call(tool: name, arguments: args, socketPath: path)
            }.handle(line: line)
        }.value
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(output)) as? [String: Any])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let content = result["content"] as? [[String: Any]]
        return (content?.first?["text"] as? String ?? "", result["isError"] as? Bool ?? false)
    }

    func testDefaultControllerDoesNotListenUnderTests() {
        let controller = MCPController()
        controller.sync(enabled: true) { .disabled }
        XCTAssertEqual(controller.state, .off)
    }

    func testNotListeningUntilEnabled() {
        model.preference.mcp.enabled = false
        model.syncMCPServer()
        XCTAssertEqual(model.mcp.state, .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
    }

    func testRoundTripAndPermissions() async throws {
        model.syncMCPServer()
        XCTAssertEqual(model.mcp.state, .listening)
        let socketMode = try FileManager.default.attributesOfItem(atPath: socketPath)[.posixPermissions] as? Int
        XCTAssertEqual(socketMode, 0o600)
        let directory = (socketPath as NSString).deletingLastPathComponent
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? Int
        XCTAssertEqual(directoryMode, 0o700)

        let answer = try await bridgeCall("search_media", ["query": "clubmed"])
        XCTAssertFalse(answer.isError, answer.text)
        XCTAssertTrue(answer.text.contains(sea.uuidString))
    }

    func testSwitchingOffAndOnAgainWithoutRestartingTheClient() async throws {
        let cold = try await bridgeCall("list_warehouses")
        XCTAssertTrue(cold.isError)
        XCTAssertEqual(cold.text, MCPMessages.notRunning)

        model.syncMCPServer()
        let warm = try await bridgeCall("list_warehouses")
        XCTAssertFalse(warm.isError, warm.text)

        model.updateMCPEnabled(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        let off = try await bridgeCall("list_warehouses")
        XCTAssertTrue(off.isError)

        model.updateMCPEnabled(true)
        let again = try await bridgeCall("list_warehouses")
        XCTAssertFalse(again.isError, again.text)
    }

    func testSwitchingOffCutsAnOpenConnection() throws {
        model.syncMCPServer()
        let fd = MCPSocket.makeSocket(timeout: 5)
        defer { close(fd) }
        XCTAssertTrue(MCPSocket.connect(fd: fd, to: try XCTUnwrap(MCPSocket.address(for: socketPath))))
        Thread.sleep(forTimeInterval: 0.3)
        model.updateMCPEnabled(false)
        let started = Date()
        XCTAssertNil(MCPSocket.readLine(fd, limit: 1024))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testAnswerIsDroppedWhenPermissionsChangeMidway() async {
        let allowed = model.mcpSnapshot()
        var revoked = allowed
        revoked.warehouses = []
        let sequence = SnapshotSequence([allowed, revoked])
        let result = await MCPController.answer(tool: "search_media", arguments: [:]) { sequence.next() }
        XCTAssertTrue(result.isError)
        XCTAssertEqual(text(result), MCPMessages.changed)
    }

    func testMalformedRequestAndEarlyDisconnectDoNotBreakTheServer() async throws {
        model.syncMCPServer()
        let address = try XCTUnwrap(MCPSocket.address(for: socketPath))
        let path = socketPath
        let reply = await Task.detached { () -> String in
            let fd = MCPSocket.makeSocket(timeout: 5)
            defer { close(fd) }
            guard let address = MCPSocket.address(for: path), MCPSocket.connect(fd: fd, to: address) else { return "" }
            _ = MCPSocket.writeAll(fd, Data("this is not json\n".utf8))
            return MCPSocket.readLine(fd, limit: 4096).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }.value
        XCTAssertTrue(reply.contains("Malformed request"))

        // Ask, then hang up before the answer: the server's write must not raise SIGPIPE.
        let fd = MCPSocket.makeSocket(timeout: 5)
        XCTAssertTrue(MCPSocket.connect(fd: fd, to: address))
        _ = MCPSocket.writeAll(fd, Data(#"{"tool":"search_media","arguments":{}}"#.utf8 + [0x0A]))
        close(fd)
        try await Task.sleep(nanoseconds: 400_000_000)

        let answer = try await bridgeCall("list_warehouses")
        XCTAssertFalse(answer.isError, answer.text)
    }

    func testStaleSocketIsReplacedAndALiveOneIsNotStolen() throws {
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var address = try XCTUnwrap(MCPSocket.address(for: socketPath))
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        close(stale)

        let first = MCPSocketServer(path: socketPath) { _, _ in .error("first") }
        try first.start()
        defer { first.stop() }
        let second = MCPSocketServer(path: socketPath) { _, _ in .error("second") }
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual(error as? MCPSocketServerError, .alreadyServing)
        }
        second.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))
    }

    func testRefusesToReplaceSomethingThatIsNotASocket() throws {
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: socketPath))
        let server = MCPSocketServer(path: socketPath) { _, _ in .error("x") }
        XCTAssertThrowsError(try server.start())
        XCTAssertEqual(try String(contentsOfFile: socketPath, encoding: .utf8), "keep me")
    }

    func testPathLongerThanSunPathIsRefused() {
        let server = MCPSocketServer(path: "/tmp/" + String(repeating: "a", count: 120)) { _, _ in .error("x") }
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? MCPSocketServerError, .pathTooLong)
        }
    }
}

@MainActor
private final class SnapshotSequence {
    private var values: [MCPSnapshot]
    init(_ values: [MCPSnapshot]) { self.values = values }
    func next() -> MCPSnapshot {
        values.count > 1 ? values.removeFirst() : values[0]
    }
}

// MARK: - QA regressions

/// 1. A warehouse nested inside an allowed one, and not itself allowed, must not leak through the outer one.
@MainActor
final class MCPNestedWarehouseTests: MCPWarehouseTestCase {
    let inner = UUID()
    let privateA = UUID(), privateCopy = UUID(), privateOriginal = UUID(), privateEdit = UUID(), twin = UUID()
    var innerRoot: URL { rootA.appendingPathComponent("Private") }

    override func setUp() async throws {
        try await super.setUp()
        try FileManager.default.createDirectory(at: innerRoot, withIntermediateDirectories: true)
        let db = try WarehouseDatabase(rootURL: rootA, warehouseID: whA)
        try db.insert(snap(privateA, "Private/diary.jpg", hash: "p", captured: 0,
                           tags: [.user(category: "custom", value: "diarytag")]))
        try db.insert(snap(privateCopy, "Private/deep/diary2.jpg", hash: "p", captured: 0))
        // Identical to a file outside: the group must not survive with a hidden member.
        try db.insert(snap(twin, "Private/song-copy.mp3", hash: "h-audio/song.mp3", captured: nil))
        try db.insert(snap(privateOriginal, "Private/IMG_9.HEIC", phash: "ffffffffffffffff", captured: 86_400 * 40,
                           gps: (35.0, 139.0)))
        try db.insert(snap(privateEdit, "Private/IMG_9_edit.jpg", phash: "ffffffffffffffff", captured: 86_400 * 45))
        try db.refreshDuplicateGroups(hashes: [])
        db.close()
        _ = try writeThumbnail(root: rootA, id: privateA)
        model.preference.warehouses.append(
            WarehousePreference(id: inner, name: "PrivateOne", path: innerRoot.path, bookmark: nil)
        )
        model.refreshOnlineState()
        model.reloadFootage()
    }

    private var privateIDs: [String] {
        [privateA, privateCopy, twin, privateOriginal, privateEdit].map(\.uuidString)
    }

    private func assertInnerHidden(file: StaticString = #filePath, line: UInt = #line) throws {
        let ids = privateIDs
        var combined = ""
        for tool in MCPTools.names {
            var arguments: [String: Any] = [:]
            if tool == "get_media" || tool == "get_thumbnails" { arguments["ids"] = ids }
            if tool == "search_media" { arguments["status"] = "all" }
            let result = call(tool, arguments)
            XCTAssertFalse(result.isError, tool, file: file, line: line)
            XCTAssertFalse(result.content.contains { $0["type"] as? String == "image" }, tool, file: file, line: line)
            // not_found echoes the ids that were asked for; everything else must not mention them.
            if tool != "get_media", tool != "get_thumbnails" {
                combined += text(result)
            }
        }
        for needle in ids + ["diary", "IMG_9", "song-copy", "Private"] {
            XCTAssertFalse(combined.contains(needle), needle, file: file, line: line)
        }
        XCTAssertEqual((try object("get_media", ["ids": ids])["items"] as? [Any])?.count, 0, file: file, line: line)
        let counts = (try object("list_warehouses")["warehouses"] as? [[String: Any]])?.first?["counts"] as? [String: Int]
        XCTAssertEqual(counts?["available"], 6, file: file, line: line)
    }

    func testDisallowedNestedWarehouseIsHiddenEverywhere() throws {
        try assertInnerHidden()
        XCTAssertEqual(try object("search_media", ["folder": "Private"])["total"] as? Int, 0)
        XCTAssertEqual(try object("search_media", ["query": "diarytag"])["total"] as? Int, 0)
        XCTAssertEqual(try object("list_duplicates")["total"] as? Int, 1)
        XCTAssertEqual(try object("find_retouches")["total"] as? Int, 1)
    }

    func testAllowingTheNestedWarehouseShowsIt() throws {
        model.updateMCPAllowed(true, warehouseID: inner)
        XCTAssertEqual(try object("search_media", ["query": "diarytag"])["total"] as? Int, 1)
    }

    func testOfflineNestedWarehouseStaysHiddenEvenIfAllowed() throws {
        model.updateMCPAllowed(true, warehouseID: inner)
        try FileManager.default.removeItem(at: innerRoot)
        model.refreshOnlineState()
        try assertInnerHidden()
    }

    func testEjectedNestedWarehouseIsHidden() async throws {
        model.updateMCPAllowed(true, warehouseID: inner)
        await model.releaseWarehouse(inner)
        XCTAssertTrue(model.isManuallyEjected(inner))
        try assertInnerHidden()
        ThumbnailWriteGate.shared.unblock(root: innerRoot)
    }

    func testRemovedWarehouseWithItsOwnRolltagFolderStaysHidden() throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: innerRoot.appendingPathComponent(".rolltag").path))
        model.removeWarehouse(id: inner)
        model.reloadFootage()
        XCTAssertTrue(model.mcpSnapshot().hiddenRoots.allSatisfy { $0 != innerRoot.path })
        try assertInnerHidden()
    }

    func testPermissionComparisonNoticesANewNestedWarehouse() {
        let before = model.mcpSnapshot()
        model.preference.warehouses.append(
            WarehousePreference(id: UUID(), name: "New", path: rootA.appendingPathComponent("trip").path, bookmark: nil)
        )
        XCTAssertFalse(model.mcpSnapshot().samePermissions(as: before))
    }

    func testAllowedNestedWarehouseInsideADisallowedOneIsStillVisible() throws {
        let boundary = MCPBoundary(visibleRootPaths: [innerRoot.path], hiddenRootPaths: [rootA.path])
        let db = try WarehouseDatabase(rootURL: innerRoot, warehouseID: inner)
        try db.insert(snap(UUID(), "mine.jpg", captured: 0))
        let runtime = WarehouseRuntime(
            preference: WarehousePreference(id: inner, name: "PrivateOne", path: innerRoot.path, bookmark: nil),
            isOnline: true, isReconciling: false, footage: try db.allFootage(), groups: []
        )
        db.close()
        XCTAssertEqual(boundary.filtered(runtime)?.footage.count, 1)
    }

    func testBoundaryComparesComponentsCaseAndSymlinks() throws {
        let manager = FileManager.default
        for name in ["Keep", "KeepOut", "Shut"] {
            try manager.createDirectory(at: temp.appendingPathComponent("C/\(name)"), withIntermediateDirectories: true)
        }
        let root = temp.appendingPathComponent("C")
        let alias = temp.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: root.appendingPathComponent("Shut"))
        try Data("x".utf8).write(to: temp.appendingPathComponent("outside.jpg"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("escape.jpg"), withDestinationURL: temp.appendingPathComponent("outside.jpg"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("shortcut"), withDestinationURL: root.appendingPathComponent("Shut"))

        let paths = ["Keep/a.jpg", "KeepOut/b.jpg", "Shut/c.jpg", "shortcut/d.jpg", "escape.jpg", "../e.jpg", "f.jpg"]
        let template = try XCTUnwrap(model.warehouses.first { $0.id == whA }?.footageByID[song])
        let footage = paths.map { path -> Footage in
            var item = template
            item.id = UUID()
            item.relativePath = path
            return item
        }
        let runtime = WarehouseRuntime(
            preference: WarehousePreference(id: UUID(), name: "C", path: root.path, bookmark: nil),
            isOnline: true, isReconciling: false, footage: footage, groups: []
        )
        func kept(_ hidden: [String]) -> [String]? {
            MCPBoundary(visibleRootPaths: [root.path], hiddenRootPaths: hidden).filtered(runtime)?.footage.map(\.relativePath)
        }
        XCTAssertEqual(kept([alias.path]), ["Keep/a.jpg", "KeepOut/b.jpg", "f.jpg"], "hidden root given through a symlink")
        XCTAssertEqual(kept([root.path + "/keep"]), ["KeepOut/b.jpg", "Shut/c.jpg", "shortcut/d.jpg", "f.jpg"], "case differs; KeepOut is not under Keep")
        XCTAssertNil(kept([root.path]), "same folder registered twice, one not allowed")
    }
}

/// 2. Slow queries: busy is not "not running", and abandoned work is cancelled.
final class MCPTimeoutTests: XCTestCase {
    private var directory: URL!
    private var path: String { directory.appendingPathComponent("t.sock").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rtmcp-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func slowServer(deadline: TimeInterval, cancelled: XCTestExpectation) -> MCPSocketServer {
        MCPSocketServer(path: path, deadline: deadline) { _, _ in
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                cancelled.fulfill()
            }
            return .error("finished")
        }
    }

    private func text(_ result: [String: Any]) -> String {
        (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    }

    func testServerDeadlineAnswersBusyAndCancelsTheWork() throws {
        let cancelled = expectation(description: "handler cancelled")
        let server = slowServer(deadline: 0.4, cancelled: cancelled)
        try server.start()
        defer { server.stop() }
        let result = MCPSocketClient.call(tool: "search_media", arguments: [:], socketPath: path, timeout: 10)
        XCTAssertEqual(text(result), MCPMessages.busy)
        wait(for: [cancelled], timeout: 5)
    }

    func testClientTimeoutSaysBusyAndItsDisconnectCancelsTheWork() throws {
        let cancelled = expectation(description: "handler cancelled")
        let server = slowServer(deadline: 60, cancelled: cancelled)
        try server.start()
        defer { server.stop() }
        let result = MCPSocketClient.call(tool: "search_media", arguments: [:], socketPath: path, timeout: 1)
        XCTAssertEqual(text(result), MCPMessages.busy)
        wait(for: [cancelled], timeout: 5)
    }

    func testNobodyListeningStillSaysNotRunning() {
        let result = MCPSocketClient.call(tool: "search_media", arguments: [:], socketPath: path, timeout: 1)
        XCTAssertEqual(text(result), MCPMessages.notRunning)
    }

    func testCancelledToolCallStopsEarly() async {
        let template = Footage(
            id: UUID(), warehouseID: UUID(), relativePath: "a.jpg", filename: "a.jpg", size: 1, mtime: 1,
            status: .available, createdAt: Date(), updatedAt: Date(), userNotes: "", tags: []
        )
        let runtime = WarehouseRuntime(
            preference: WarehousePreference(id: template.warehouseID, name: "T", path: directory.path, bookmark: nil),
            isOnline: true, isReconciling: false, footage: [template], groups: []
        )
        let snapshot = MCPSnapshot(enabled: true, shareGPS: false, warehouses: [runtime], catalog: TagCatalog(categories: []), glossary: .empty)
        let message = await Task.detached { () -> String in
            withUnsafeCurrentTask { $0?.cancel() }
            return MCPTools.call("search_media", arguments: ["query": "a"], snapshot: snapshot).content.first?["text"] as? String ?? ""
        }.value
        XCTAssertEqual(message, MCPMessages.busy)
    }

    func testRankAndRetouchStopWhenCancelled() {
        let footage = Footage(
            id: UUID(), warehouseID: UUID(), relativePath: "a.jpg", filename: "a.jpg", size: 1, mtime: 1,
            status: .available, createdAt: Date(), updatedAt: Date(), userNotes: "", tags: []
        )
        let context = SearchService.Context(warehouseName: "", warehousePath: "", isOnline: true)
        let catalog = TagCatalog(categories: [])
        XCTAssertEqual(SearchService.rank(query: "a", items: [(footage, context)], catalog: catalog).count, 1)
        XCTAssertTrue(SearchService.rank(query: "a", items: [(footage, context)], catalog: catalog, isCancelled: { true }).isEmpty)
        var asked = false
        let runtime = WarehouseRuntime(
            preference: WarehousePreference(id: footage.warehouseID, name: "T", path: "/nonexistent", bookmark: nil),
            isOnline: true, isReconciling: false, footage: [footage], groups: []
        )
        XCTAssertTrue(RetouchIndex.resolve(warehouses: [runtime], scopes: [], isCancelled: { asked = true; return true }).isEmpty)
        XCTAssertTrue(asked)
    }

    func testQueryWordCountIsCapped() {
        let snapshot = MCPSnapshot(enabled: true, shareGPS: false, warehouses: [], catalog: TagCatalog(categories: []), glossary: .empty)
        let words = (0...MCPTools.maxQueryWords).map { "w\($0)" }
        XCTAssertTrue(MCPTools.call("search_media", arguments: ["query": words.joined(separator: " ")], snapshot: snapshot).isError)
        XCTAssertFalse(MCPTools.call("search_media", arguments: ["query": words.dropLast().joined(separator: " ")], snapshot: snapshot).isError)
    }

    func testYearSearchMatchesWhatTheDateFormatterDid() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let dates = [
            calendar.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 23, minute: 59, second: 59))!,
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 0, minute: 0, second: 1))!,
            calendar.date(from: DateComponents(year: 2015, month: 6, day: 15))!,
        ]
        for date in dates {
            var footage = Footage(
                id: UUID(), warehouseID: UUID(), relativePath: "zz", filename: "zz", size: 1, mtime: 1,
                status: .available, createdAt: date, updatedAt: date, userNotes: "", tags: []
            )
            footage.capturedAt = date
            for token in ["2014", "2015", "2025", "2026", "202", "02026", "abcd"] {
                let expected: Double = formatter.string(from: date) == token ? 25 : 0
                XCTAssertEqual(
                    SearchService.score(footage: footage, tokens: [token], catalog: TagCatalog(categories: []), locale: "en"),
                    expected, "\(date) \(token)"
                )
            }
        }
    }
}

/// 3 and 4. GPS off: AI free text is hidden wherever it sits, and date order follows the returned clock.
@MainActor
final class MCPGPSOffTests: MCPWarehouseTestCase {
    func testAIKeywordsAreHiddenOnFilesWithoutGPS() throws {
        // `clip` has no coordinates: the state left behind by cleared itinerary GPS or a duplicate merge.
        XCTAssertNil(model.footage(id: clip)?.latitude)
        XCTAssertEqual(try object("search_media", ["query": "chair"])["total"] as? Int, 0)
        XCTAssertEqual(try object("search_media", ["tags_any": ["custom/chair"]])["total"] as? Int, 0)
        XCTAssertFalse(text(call("get_media", ["ids": [clip.uuidString]])).contains("chair"))
        XCTAssertFalse(text(call("list_tags")).contains("chair"))
        model.updateMCPShareGPS(true)
        XCTAssertEqual(try object("search_media", ["query": "chair"])["total"] as? Int, 1)
    }

    func testOnlyCatalogIDsSurviveAsAITags() throws {
        let catalog = TagCatalogLoader.load()
        var footage = try XCTUnwrap(model.footage(id: clip))
        footage.tags = [
            .ai(category: "place", value: "temple"), .ai(category: "place", value: "Otaru"),
            .ai(category: "Otaru", value: "city"), .ai(category: "custom", value: "city"),
            .user(category: "custom", value: "mine"),
        ]
        let runtime = try XCTUnwrap(model.warehouses.first { $0.id == whA }).updating(footage: [footage])
        let visible = MCPTools.visibleFootage(runtime, shareGPS: false, catalog: catalog)
        XCTAssertEqual(visible[0].tags.map(\.identityKey), ["place/temple", "custom/mine"])
    }

    func testTheCatalogPlaceVocabularyIsGeneric() throws {
        // AI catalog tags are shared with GPS off because of this: place values are kinds of place, never names.
        let place = try XCTUnwrap(TagCatalogLoader.load().categories.first { $0.id == "place" })
        XCTAssertEqual(Set(place.tags.map(\.id)), [
            "city", "street", "indoor", "outdoor", "home", "nature", "forest", "mountain", "ocean", "river", "rural",
            "airport", "station", "market", "temple", "office", "factory", "school", "restaurant", "rooftop", "underwater",
        ])
    }

    private func orderedIDs(_ order: String) throws -> [String] {
        let result = try object("search_media", ["sort": "captured_at", "order": order, "folder": "zones"])
        return (result["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    func testCapturedAtSortUsesTheReturnedCameraClock() throws {
        // By UTC the Tokyo file is first; by the camera clocks that are returned, the London file is.
        let tokyo = UUID(), london = UUID(), undated = UUID()
        let db = try WarehouseDatabase(rootURL: rootA, warehouseID: whA)
        try db.insert(snap(tokyo, "zones/a.jpg", captured: 0, local: "2026-10-05T18:00:00"))
        try db.insert(snap(london, "zones/b.jpg", captured: 3600, local: "2026-10-05T11:00:00"))
        try db.insert(snap(undated, "zones/c.jpg", captured: nil))
        db.close()
        model.reloadFootage()
        XCTAssertEqual(try orderedIDs("asc"), [london, tokyo, undated].map(\.uuidString))
        XCTAssertEqual(try orderedIDs("desc"), [tokyo, london, undated].map(\.uuidString))
        model.updateMCPShareGPS(true)
        XCTAssertEqual(try orderedIDs("asc"), [tokyo, london, undated].map(\.uuidString))
    }
}

/// 5. Nothing below the warehouse root may be a symlink on the way to a thumbnail.
@MainActor
final class MCPThumbnailSymlinkTests: MCPWarehouseTestCase {
    private func assertRefusedWhenSymlinked(_ relative: String) throws {
        _ = try writeThumbnail(root: rootA, id: sea)
        XCTAssertNotNil(MCPTools.storedThumbnail(root: rootA, id: sea))
        let original = rootA.appendingPathComponent(relative)
        let moved = temp.appendingPathComponent("moved-away")
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: moved)
        XCTAssertNil(MCPTools.storedThumbnail(root: rootA, id: sea))
    }

    func testSymlinkedRolltagFolder() throws {
        try assertRefusedWhenSymlinked(".rolltag")
    }

    func testSymlinkedThumbsFolder() throws {
        try assertRefusedWhenSymlinked(".rolltag/thumbs")
    }

    func testRootReachedThroughASymlinkStillWorks() throws {
        _ = try writeThumbnail(root: rootA, id: sea)
        let link = temp.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rootA)
        XCTAssertNotNil(MCPTools.storedThumbnail(root: link, id: sea))
    }
}

/// 6. A socket file left by a crash is cleaned up at launch while MCP is off.
@MainActor
final class MCPStaleSocketTests: XCTestCase {
    private var directory: URL!
    private var path: String { directory.appendingPathComponent("t.sock").path }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rtmcp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func leaveStaleSocket() throws {
        var address = try XCTUnwrap(MCPSocket.address(for: path))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        close(fd)
    }

    func testRemovedOnLaunchWhenOff() throws {
        try leaveStaleSocket()
        MCPController(socketPath: path).sync(enabled: false) { .disabled }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testAppModelLaunchPathRemovesIt() throws {
        try leaveStaleSocket()
        let model = AppModel(
            store: PreferenceStore(homeDirectory: directory), catalog: TagCatalog(categories: []),
            mcp: MCPController(socketPath: path)
        )
        model.syncMCPServer()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testASocketSomebodyIsListeningOnIsKept() throws {
        let server = MCPSocketServer(path: path) { _, _ in .error("x") }
        try server.start()
        defer { server.stop() }
        MCPController(socketPath: path).sync(enabled: false) { .disabled }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testARegularFileIsKept() throws {
        try Data("keep".utf8).write(to: URL(fileURLWithPath: path))
        MCPController(socketPath: path).sync(enabled: false) { .disabled }
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "keep")
    }

    func testDefaultControllerTouchesNothingUnderTests() throws {
        let controller = MCPController()
        controller.sync(enabled: false) { .disabled }
        XCTAssertEqual(controller.state, .off)
    }
}
