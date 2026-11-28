import Foundation

struct ItineraryStay: Equatable, Hashable, Sendable {
    var start: Date
    var end: Date
    var latitude: Double
    var longitude: Double
    var altitude: Double?

    func contains(_ date: Date, pad: TimeInterval) -> Bool {
        date >= start.addingTimeInterval(-pad) && date <= end.addingTimeInterval(pad)
    }

    func point(at date: Date) -> GPXPoint {
        GPXPoint(time: date, latitude: latitude, longitude: longitude, altitude: altitude)
    }

    var timeText: String {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: start)
    }
}

enum ItineraryGuessRelation: Equatable, Sendable {
    case insideStay
    case previousStay
    case nextStay
    case editedCopy
}

struct ItineraryGapPreview: Equatable, Sendable {
    var footageID: UUID
    var relation: ItineraryGuessRelation
}

struct ItineraryPlaceGuess: Equatable, Sendable {
    var point: GPXPoint
    var relation: ItineraryGuessRelation
    var previous: ItineraryStay?
    var next: ItineraryStay?
    var editedFromID: UUID?

    var isGap: Bool {
        relation == .previousStay || relation == .nextStay
    }

    func stay(for relation: ItineraryGuessRelation) -> ItineraryStay? {
        switch relation {
        case .previousStay: previous
        case .nextStay: next
        default: nil
        }
    }
}

/// 一趟行程推測位置要用的東西：時區、每支對齊後的時間、停留段、可當修圖原圖的照片。
/// 以前每支沒 GPS 的檔都把整趟重算一次（上千支就是上百萬次解時間），改成一趟只算一次，用到才算。
final class ItineraryGuessContext {
    let members: [Footage]
    let offsets: [String: FolderTimeOffset]
    let fallbackGPX: GPXTrack?
    /// 使用者在「修圖確認」按過「不是」的檔，不再當修圖。
    let declinedRetouchIDs: Set<UUID>

    init(
        members: [Footage],
        offsets: [String: FolderTimeOffset],
        fallbackGPX: GPXTrack? = nil,
        declinedRetouchIDs: Set<UUID> = []
    ) {
        self.members = members
        self.offsets = offsets
        self.fallbackGPX = fallbackGPX
        self.declinedRetouchIDs = declinedRetouchIDs
    }

    private(set) lazy var zone: TimeZone = ItineraryBuilder.shootingTimeZone(from: members)

    private var instants: [UUID: Date?] = [:]

    /// 被問的那一支直接算（formatter 已共用，很便宜）；成員之間互查才走快取。
    func instant(of footage: Footage) -> Date? {
        ItineraryBuilder.alignedInstant(of: footage, zone: zone, offsets: offsets)
    }

    private func memberInstant(of footage: Footage) -> Date? {
        if let cached = instants[footage.id] { return cached }
        let value = ItineraryBuilder.alignedInstant(of: footage, zone: zone, offsets: offsets)
        instants[footage.id] = .some(value)
        return value
    }

    /// 有檔頭 GPS 的照片／影片（含所在資料夾），依時間排好、去掉 GPS 亂跳的點。
    private lazy var cleanedAnchorEntries: [(point: GPXPoint, folder: String)] = {
        let raw = members.compactMap { item -> (point: GPXPoint, folder: String)? in
            guard ItineraryBuilder.isReliableGPSAnchor(item),
                  let latitude = item.latitude, let longitude = item.longitude,
                  let time = memberInstant(of: item)
            else { return nil }
            return (
                GPXPoint(time: time, latitude: latitude, longitude: longitude, altitude: item.altitude),
                WarehouseFolderTree.normalize(item.directoryPath)
            )
        }
        .sorted { $0.point.time < $1.point.time }
        // 去亂跳只會丟點、不會換順序，照順序對回去就知道每一點是哪個資料夾的。
        let cleaned = ItineraryBuilder.cleanedGuessAnchors(raw.map(\.point))
        var kept: [(point: GPXPoint, folder: String)] = []
        var next = 0
        for entry in raw where next < cleaned.count {
            let point = cleaned[next]
            if entry.point.time == point.time,
               abs(entry.point.latitude - point.latitude) < 1e-7,
               abs(entry.point.longitude - point.longitude) < 1e-7 {
                kept.append(entry)
                next += 1
            }
        }
        return kept
    }()

    private(set) lazy var anchors: [GPXPoint] = cleanedAnchorEntries.map(\.point)

    private(set) lazy var stays: [ItineraryStay] = ItineraryBuilder.clusterStays(anchors)

    /// 去掉亂跳後的錨點：時間與所在資料夾。修圖判定只看「別台」，同一個資料夾的不算；別台一次 GPS 亂跳也擋不了。
    private lazy var gateAnchors: [(time: Date, folder: String)] = cleanedAnchorEntries.map { ($0.point.time, $0.folder) }

    /// 前後三十分鐘內，別的資料夾（別台機器）有沒有拍到有 GPS 的。
    func hasNearbyAnchorFromAnotherFolder(at date: Date, folder: String) -> Bool {
        let window = ItineraryBuilder.nearbyShotWindow
        let start = date.addingTimeInterval(-window)
        var low = 0
        var high = gateAnchors.count
        while low < high {
            let mid = (low + high) / 2
            if gateAnchors[mid].time < start { low = mid + 1 } else { high = mid }
        }
        let own = WarehouseFolderTree.normalize(folder)
        var index = low
        while index < gateAnchors.count, gateAnchors[index].time.timeIntervalSince(date) <= window {
            if gateAnchors[index].folder != own { return true }
            index += 1
        }
        return false
    }

    /// 同一趟多台機器一起拍：手機有 GPS、相機／空拍沒有，時間很近就是在附近。
    /// 前後各找最近一張有 GPS 的；兩張都在時間窗內就依時間內插（移動中也對），只有一張就用那張。
    func nearbyPoint(at date: Date) -> GPXPoint? {
        guard !anchors.isEmpty else { return nil }
        var low = 0
        var high = anchors.count
        while low < high {
            let mid = (low + high) / 2
            if anchors[mid].time < date { low = mid + 1 } else { high = mid }
        }
        let window = ItineraryBuilder.nearbyShotWindow
        let before = low > 0 ? anchors[low - 1] : nil
        let after = low < anchors.count ? anchors[low] : nil
        let usableBefore = before.flatMap { date.timeIntervalSince($0.time) <= window ? $0 : nil }
        let usableAfter = after.flatMap { $0.time.timeIntervalSince(date) <= window ? $0 : nil }
        switch (usableBefore, usableAfter) {
        case let (before?, after?):
            let span = after.time.timeIntervalSince(before.time)
            guard span > 0 else { return after.moved(to: date) }
            let t = date.timeIntervalSince(before.time) / span
            return GPXPoint(
                time: date,
                latitude: before.latitude + (after.latitude - before.latitude) * t,
                longitude: before.longitude + (after.longitude - before.longitude) * t,
                altitude: before.altitude ?? after.altitude
            )
        case let (before?, nil):
            return before.moved(to: date)
        case let (nil, after?):
            return after.moved(to: date)
        default:
            return nil
        }
    }

    private struct EditedCandidate {
        var id: UUID
        var bits: UInt64?
        var hash: String
        var point: GPXPoint
    }

    /// 有檔頭 GPS、有畫面指紋的照片，依原本成員順序。
    private lazy var editedCandidates: [EditedCandidate] = members.compactMap { other in
        guard other.status == .available,
              other.mediaKind == .image,
              ItineraryBuilder.isReliableGPSAnchor(other),
              let hash = other.phash, !hash.isEmpty,
              let time = memberInstant(of: other),
              let latitude = other.latitude, let longitude = other.longitude
        else { return nil }
        return EditedCandidate(
            id: other.id,
            bits: Self.bits(hash),
            hash: hash,
            point: GPXPoint(time: time, latitude: latitude, longitude: longitude, altitude: other.altitude)
        )
    }

    /// 只比畫面指紋：沒 GPS 的照片，跟二十分鐘以前某張有 GPS 的照片長得幾乎一樣。
    /// 天空、海這種畫面很容易撞，所以要不要當修圖由 `retouchOriginal(for:)` 決定。
    func editedOriginal(for footage: Footage) -> (id: UUID, point: GPXPoint)? {
        guard !footage.captureMetadata.hasGPS,
              footage.status == .available,
              footage.mediaKind == .image,
              !ItineraryBuilder.isCameraOriginalFormat(footage.relativePath),
              !ItineraryBuilder.hasCameraFileName(footage.filename),
              let hash = footage.phash, !hash.isEmpty,
              let later = instant(of: footage)
        else { return nil }
        let bits = Self.bits(hash)
        var best: (id: UUID, point: GPXPoint, distance: Int)?
        for other in editedCandidates where other.id != footage.id {
            guard later.timeIntervalSince(other.point.time) >= ItineraryBuilder.editedMinLag else { continue }
            let distance: Int
            if let bits, let otherBits = other.bits, hash.count == other.hash.count {
                distance = (bits ^ otherBits).nonzeroBitCount
            } else {
                distance = SearchService.hamming(hash, other.hash)
            }
            guard distance <= ItineraryBuilder.editedPhashMaxDistance else { continue }
            if let current = best {
                if distance > current.distance { continue }
                if distance == current.distance, other.point.time <= current.point.time { continue }
            }
            best = (other.id, other.point, distance)
        }
        return best.map { ($0.id, $0.point) }
    }

    /// 真的當成修圖的原圖：畫面指紋對得上，而且前後三十分鐘內別台（別的資料夾）沒拍到有 GPS 的。
    /// 同一趟幾台機器一起拍，時間很近就是在附近；相機原檔跟手機拍的海撞指紋，不能因此跑到幾十公里外。
    /// 同一個資料夾的不擋：手機旅途中修一張再存回來，旁邊就是自己剛拍的照片。
    /// 相機原檔格式（HIF、ARW…）不會是匯出，`editedOriginal` 直接跳過。
    /// 使用者說過不是修圖、或已標成修圖的，跟「修圖確認」一樣跳過。
    func retouchOriginal(for footage: Footage) -> (id: UUID, point: GPXPoint)? {
        guard !declinedRetouchIDs.contains(footage.id), !footage.hasRetouchTag else { return nil }
        guard let time = instant(of: footage),
              !hasNearbyAnchorFromAnotherFolder(at: time, folder: footage.directoryPath)
        else { return nil }
        return editedOriginal(for: footage)
    }

    /// 順序：GPX 軌跡 → 修圖原圖（別台附近沒拍時）→ 前後三十分鐘有 GPS 的 → 停留段。
    func guess(for footage: Footage) -> ItineraryPlaceGuess? {
        let time = instant(of: footage)
        if let time, let fallbackGPX, let point = fallbackGPX.location(at: time) {
            return ItineraryPlaceGuess(
                point: point,
                relation: .insideStay,
                previous: nil,
                next: nil,
                editedFromID: nil
            )
        }
        if let edited = retouchOriginal(for: footage) {
            return ItineraryPlaceGuess(
                point: GPXPoint(
                    time: time ?? edited.point.time,
                    latitude: edited.point.latitude,
                    longitude: edited.point.longitude,
                    altitude: edited.point.altitude
                ),
                relation: .editedCopy,
                previous: nil,
                next: nil,
                editedFromID: edited.id
            )
        }
        guard let time else { return nil }
        if let point = nearbyPoint(at: time) {
            let stayGuess = ItineraryBuilder.placeGuess(at: time, stays: stays)
            return ItineraryPlaceGuess(
                point: point,
                relation: .insideStay,
                previous: stayGuess?.previous,
                next: stayGuess?.next,
                editedFromID: nil
            )
        }
        return ItineraryBuilder.placeGuess(at: time, stays: stays)
    }

    /// 畫面指紋是 0／1 字串。64 位以內轉成整數，比字元逐一比快很多。
    private static func bits(_ hash: String) -> UInt64? {
        guard hash.count <= 64 else { return nil }
        return UInt64(hash, radix: 2)
    }
}

extension ItineraryBuilder {
    /// 同一段「待在這裡」的半徑。餐廳、公園內走動算一段；跨到下一區就切斷。
    static let stayRadiusMeters: Double = 500
    /// 進出這段前後還算在這裡（結帳、走出門）。
    static let stayPad: TimeInterval = 20 * 60
    /// 沒 GPS 的檔，前後這段時間內有別台拍到有 GPS 的，就當成在那附近。
    static let nearbyShotWindow: TimeInterval = 30 * 60
    /// 修圖檔畫面指紋最多差幾 bit（64 bit 平均 hash）。搜尋用 8，這裡嚴一點。
    static let editedPhashMaxDistance = 6
    /// 時間明顯晚於原圖才當成匯出／修圖，避免連拍互認。
    static let editedMinLag: TimeInterval = 20 * 60
    static let retouchTag = TagAssignment.retouch
    /// 相機直接寫出的原檔，不會是修圖匯出：看副檔名和檔名，兩份清單放在一起。
    /// 副檔名：JPG、HEIC（iPhone）、PNG、TIFF、DNG 可能是匯出，不在這裡；Sony 寫的是 HEIF。
    static let cameraOriginalExtensions: Set<String> = [
        "hif", "heif", "arw", "cr2", "cr3", "nef", "raf", "orf", "rw2", "srw", "pef",
    ]
    /// 檔名開頭（不分大小寫）：DJI、Sony／Nikon 的 DSC、GoPro。IMG_ 跟 iPhone 共用，不放。
    static let cameraFileNamePrefixes: [String] = ["dji_", "dsc", "_dsc", "gopr", "gx0", "gh0"]

    static func isCameraOriginalFormat(_ path: String) -> Bool {
        cameraOriginalExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// 相機命名的檔：上面那些開頭，或 Sony 影片 C0001 這種（C 加四位數字）。
    static func hasCameraFileName(_ filename: String) -> Bool {
        let name = ((filename as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        if cameraFileNamePrefixes.contains(where: { name.hasPrefix($0) }) { return true }
        let chars = Array(name)
        return chars.count >= 5 && chars[0] == "c" && chars[1...4].allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func placeGuess(
        for footage: Footage,
        members: [Footage],
        offsets: [String: FolderTimeOffset],
        fallbackGPX: GPXTrack? = nil,
        declinedRetouchIDs: Set<UUID> = []
    ) -> ItineraryPlaceGuess? {
        ItineraryGuessContext(
            members: members,
            offsets: offsets,
            fallbackGPX: fallbackGPX,
            declinedRetouchIDs: declinedRetouchIDs
        ).guess(for: footage)
    }

    static func suggestedPoint(
        for footage: Footage,
        members: [Footage],
        offsets: [String: FolderTimeOffset],
        fallbackGPX: GPXTrack? = nil
    ) -> GPXPoint? {
        placeGuess(for: footage, members: members, offsets: offsets, fallbackGPX: fallbackGPX)?.point
    }

    /// 修圖檔確認後：帶入原圖拍攝時間（倉庫 metadata，不改原檔）。
    static func applyingOriginalCapture(_ original: Footage, to capture: MediaMetadataSnapshot) -> MediaMetadataSnapshot {
        var next = capture
        guard let time = original.capturedAt else { return next }
        next.capturedAt = time
        next.capturedAtLocal = original.capturedAtLocal
        next.capturedAtHasTimeZone = original.capturedAtHasTimeZone
        next.capturedAtSource = .original
        return next
    }

    static func stays(
        from members: [Footage],
        offsets: [String: FolderTimeOffset] = [:]
    ) -> [ItineraryStay] {
        clusterStays(cleanedGuessAnchors(gpsAnchors(from: members, offsets: offsets)))
    }

    static func placeGuess(at date: Date, stays: [ItineraryStay]) -> ItineraryPlaceGuess? {
        guard !stays.isEmpty else { return nil }
        if let stay = stays.first(where: { $0.contains(date, pad: stayPad) }) {
            return ItineraryPlaceGuess(
                point: stay.point(at: date),
                relation: .insideStay,
                previous: stays.last(where: { $0.end <= stay.start && $0.start < stay.start }),
                next: stays.first(where: { $0.start >= stay.end && $0.start > stay.start }),
                editedFromID: nil
            )
        }
        let previous = stays.last { $0.end <= date }
        let next = stays.first { $0.start >= date }
        let previousGap = previous.map { date.timeIntervalSince($0.end) }
        let nextGap = next.map { $0.start.timeIntervalSince(date) }
        let usePrevious: Bool
        switch (previousGap, nextGap) {
        case let (prev?, next?):
            usePrevious = prev <= next
        case (_?, nil):
            usePrevious = true
        case (nil, _?):
            usePrevious = false
        default:
            return nil
        }
        guard let chosen = usePrevious ? previous : next else { return nil }
        return ItineraryPlaceGuess(
            point: chosen.point(at: date),
            relation: usePrevious ? .previousStay : .nextStay,
            previous: previous,
            next: next,
            editedFromID: nil
        )
    }

    static func shootingTimeZone(from members: [Footage]) -> TimeZone {
        var counts: [Int: Int] = [:]
        for item in members where item.captureMetadata.hasGPS && item.capturedAtHasTimeZone {
            guard let utc = item.capturedAt,
                  let local = item.capturedAtLocal,
                  let civil = parseCivil(local, timeZone: TimeZone(secondsFromGMT: 0)!)
            else { continue }
            let seconds = Int((civil.timeIntervalSince(utc) / 900).rounded()) * 900
            guard abs(seconds) <= 14 * 3600 else { continue }
            counts[seconds, default: 0] += 1
        }
        if let best = counts.max(by: { $0.value < $1.value })?.key,
           let zone = TimeZone(secondsFromGMT: best) {
            return zone
        }
        if let longitude = members.first(where: { $0.captureMetadata.hasGPS })?.longitude {
            let hours = Int((longitude / 15.0).rounded())
            return TimeZone(secondsFromGMT: hours * 3600) ?? .gmt
        }
        return TimeZone(secondsFromGMT: 0) ?? .gmt
    }

    static func alignedInstant(
        of footage: Footage,
        zone: TimeZone,
        offsets: [String: FolderTimeOffset]
    ) -> Date? {
        let raw: Date?
        if footage.capturedAtHasTimeZone {
            raw = footage.capturedAt
        } else if let local = footage.capturedAtLocal, let parsed = parseCivil(local, in: zone) {
            raw = parsed
        } else {
            raw = footage.capturedAt
        }
        guard let raw else { return nil }
        return GPXMatcher.adjustedCapture(
            raw,
            folder: GPXMatcher.folder(of: footage.relativePath),
            offsets: offsets
        )
    }

    static func parseCivil(_ raw: String, in timeZone: TimeZone) -> Date? {
        parseCivil(raw, timeZone: timeZone)
    }

    static func clusterStays(_ points: [GPXPoint]) -> [ItineraryStay] {
        var stays: [ItineraryStay] = []
        var current: [GPXPoint] = []
        func flush() {
            guard let stay = stay(from: current) else { return }
            if let last = stays.last,
               ItineraryRoute.distanceMeters(
                    from: (last.latitude, last.longitude),
                    to: (stay.latitude, stay.longitude)
               ) <= stayRadiusMeters,
               stay.start.timeIntervalSince(last.end) <= 45 * 60 {
                stays[stays.count - 1] = ItineraryStay(
                    start: last.start,
                    end: max(last.end, stay.end),
                    latitude: (last.latitude + stay.latitude) / 2,
                    longitude: (last.longitude + stay.longitude) / 2,
                    altitude: stay.altitude ?? last.altitude
                )
            } else {
                stays.append(stay)
            }
            current = []
        }
        for point in points {
            guard let last = current.last else {
                current = [point]
                continue
            }
            let centroidLatitude = current.map(\.latitude).reduce(0, +) / Double(current.count)
            let centroidLongitude = current.map(\.longitude).reduce(0, +) / Double(current.count)
            let fromCentroid = ItineraryRoute.distanceMeters(
                from: (centroidLatitude, centroidLongitude),
                to: (point.latitude, point.longitude)
            )
            let fromLast = ItineraryRoute.distanceMeters(
                from: (last.latitude, last.longitude),
                to: (point.latitude, point.longitude)
            )
            if fromCentroid <= stayRadiusMeters || fromLast <= stayRadiusMeters {
                current.append(point)
            } else {
                flush()
                current = [point]
            }
        }
        flush()
        return stays
    }

    private static func gpsAnchors(
        from members: [Footage],
        offsets: [String: FolderTimeOffset]
    ) -> [GPXPoint] {
        let zone = shootingTimeZone(from: members)
        return members.compactMap { item -> GPXPoint? in
            guard isReliableGPSAnchor(item) else { return nil }
            guard let latitude = item.latitude, let longitude = item.longitude else { return nil }
            guard let time = alignedInstant(of: item, zone: zone, offsets: offsets) else { return nil }
            return GPXPoint(time: time, latitude: latitude, longitude: longitude, altitude: item.altitude)
        }
        .sorted { $0.time < $1.time }
    }

    private static func stay(from points: [GPXPoint]) -> ItineraryStay? {
        guard let first = points.first, let last = points.last else { return nil }
        return ItineraryStay(
            start: first.time,
            end: last.time,
            latitude: median(points.map(\.latitude)),
            longitude: median(points.map(\.longitude)),
            altitude: medianOptional(points.compactMap(\.altitude))
        )
    }

    private static func parseCivil(_ raw: String, timeZone: TimeZone) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for format in civilFormats {
            if let date = CivilFormatterCache.formatter(format, timeZone: timeZone).date(from: trimmed) {
                return date
            }
        }
        return nil
    }

    private static let civilFormats = [
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm:ssZ",
    ]

    private static func medianOptional(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return median(values)
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }
}

/// 建 DateFormatter 很貴。行程一次要解上千個拍攝時間，同一個時區與格式共用一個。
private enum CivilFormatterCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]

    static func formatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
        let key = "\(timeZone.identifier)|\(timeZone.secondsFromGMT())|\(format)"
        lock.lock()
        defer { lock.unlock() }
        if let cached = formatters[key] { return cached }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        formatters[key] = formatter
        return formatter
    }
}

private extension GPXPoint {
    func moved(to date: Date) -> GPXPoint {
        GPXPoint(time: date, latitude: latitude, longitude: longitude, altitude: altitude)
    }
}
