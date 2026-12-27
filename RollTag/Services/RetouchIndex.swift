import Foundation

struct RetouchCandidate: Identifiable, Hashable {
    var warehouseID: UUID
    var original: Footage
    var edited: Footage
    var distance: Int

    var id: UUID { edited.id }
}

enum RetouchStore {
    static func load(root: URL) -> Set<UUID> {
        let url = fileURL(root: root)
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoded = try? JSONDecoder().decode(RetouchReviewFile.self, from: data)
        return Set(decoded?.declinedIDs ?? [])
    }

    static func save(_ declinedIDs: Set<UUID>, root: URL) throws {
        let url = fileURL(root: root)
        _ = try WarehouseSidecar.prepareDirectory(root: root)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(RetouchReviewFile(declinedIDs: declinedIDs.sorted { $0.uuidString < $1.uuidString })).write(to: url, options: .atomic)
    }

    static func fileURL(root: URL) -> URL {
        root
            .appendingPathComponent(MediaConstants.rolltagDirectory)
            .appendingPathComponent(MediaConstants.retouchReviewName)
    }
}

private struct RetouchReviewFile: Codable {
    var declinedIDs: [UUID]
}

enum RetouchIndex {
    static func resolve(
        warehouses: [WarehouseRuntime],
        scopes: Set<FolderRef>,
        isCancelled: () -> Bool = { false }
    ) -> [RetouchCandidate] {
        warehouses.flatMap { warehouse -> [RetouchCandidate] in
            guard warehouse.isOnline, !isCancelled() else { return [] }
            let members = warehouse.footage.filter { $0.status == .available }
            // 跟行程推測同一套規則：前後三十分鐘有別台拍到 GPS 的，就不是修圖（相機原檔常跟手機的海撞指紋）。
            let context = ItineraryGuessContext(
                members: members,
                offsets: warehouse.gpx.offsets,
                declinedRetouchIDs: warehouse.declinedRetouchIDs
            )
            let gpx = warehouse.gpx
            return members.compactMap { edited -> RetouchCandidate? in
                if isCancelled() { return nil }
                // 落在套用的 GPX 時段裡的，地圖照 GPX 放（GPX 優先），這裡也不列，兩邊才一致。
                // 一個倉庫可能有好幾條 GPX、各套在不同資料夾，所以逐檔看它資料夾套的那一條，不塞單一 fallbackGPX。
                if let filename = GPXMatcher.assignedTrack(directoryPath: edited.directoryPath, assignments: gpx.assignments),
                   let track = gpx.track(named: filename)?.track,
                   GPXMatcher.belongs(
                       footage: edited,
                       filename: filename,
                       track: track,
                       assignments: gpx.assignments,
                       offsets: gpx.offsets
                   ) {
                    return nil
                }
                guard let match = context.retouchOriginal(for: edited) else { return nil }
                guard let original = warehouse.footageByID[match.id] else { return nil }
                if !scopes.isEmpty {
                    let hits = [edited, original].contains { FootageFilter.matchesScopes(footage: $0, scopes: scopes) }
                    guard hits else { return nil }
                }
                let distance: Int
                if let left = edited.phash, let right = original.phash {
                    distance = SearchService.hamming(left, right)
                } else {
                    distance = 0
                }
                return RetouchCandidate(
                    warehouseID: warehouse.id,
                    original: original,
                    edited: edited,
                    distance: distance
                )
            }
            .sorted { lhs, rhs in
                let left = lhs.edited.capturedAt ?? .distantPast
                let right = rhs.edited.capturedAt ?? .distantPast
                if left != right { return left < right }
                return lhs.edited.filename.localizedStandardCompare(rhs.edited.filename) == .orderedAscending
            }
        }
    }
}
