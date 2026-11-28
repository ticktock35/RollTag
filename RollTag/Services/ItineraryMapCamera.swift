import CoreGraphics
import Foundation

struct FittedMapRegion: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var latitudeDelta: Double
    var longitudeDelta: Double

    var isUsable: Bool {
        latitude.isFinite && longitude.isFinite
            && latitudeDelta.isFinite && longitudeDelta.isFinite
            && latitude >= -90 && latitude <= 90
            && longitude >= -180 && longitude <= 180
            && latitudeDelta > 0 && longitudeDelta > 0
            && latitudeDelta < 120 && longitudeDelta < 180
    }

    func isPlausible(forContent fit: FittedMapRegion?) -> Bool {
        guard isUsable else { return false }
        guard let fit, fit.isUsable else { return true }
        if latitudeDelta > 40, fit.latitudeDelta < 8 { return false }
        if longitudeDelta > 40, fit.longitudeDelta < 8 { return false }
        return true
    }
}

struct ItineraryMapWindow: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var latitudeDelta: Double
    var longitudeDelta: Double

    /// 經度用經度寬、緯度用緯度高。又高又窄的地圖不能拿高度當寬度，不然畫面外的點也算在裡面。
    func contains(latitude: Double, longitude: Double, pad: Double) -> Bool {
        let halfLatitude = latitudeDelta * (0.5 + pad)
        let halfLongitude = longitudeDelta * (0.5 + pad)
        return abs(latitude - self.latitude) <= halfLatitude
            && abs(longitude - self.longitude) <= halfLongitude
    }
}

enum ItineraryMapCamera {
    static let padding: Double = 1.45
    static let minDelta: Double = 0.0025
    static let singleFocusDelta: Double = 0.007
    /// 畫面外多留一點，平移一小段不必重畫。
    static let windowPad: Double = 0.45
    /// 大約 1.3 公里。比這更近就拆開數字，改成一張一顆。
    static let clusterLatitudeDelta: Double = 0.012
    /// 同一家店 GPS 幾乎重疊時，當成一疊要攤開。
    static let stackMeters: Double = 18

    static func clustersPins(latitudeDelta: Double) -> Bool {
        latitudeDelta >= clusterLatitudeDelta
    }

    /// 從清單選到一支時拉近到這個大小：剛好拆開數字，還看得到附近街區。
    static let focusLatitudeDelta: Double = 0.010

    /// 從清單選到一支時地圖要去哪。回 nil 表示不用動：它已經單獨出現在畫面中間一帶。
    /// 被收在數字裡就拉近到拆開；在畫面外就平移過去，縮放不變，才不會每點一下就跳到街道。
    static func focusWindow(
        for point: (latitude: Double, longitude: Double),
        current: ItineraryMapWindow
    ) -> ItineraryMapWindow? {
        let clustered = clustersPins(latitudeDelta: current.latitudeDelta)
        let inside = current.contains(latitude: point.latitude, longitude: point.longitude, pad: -0.1)
        if inside && !clustered { return nil }
        var latitudeDelta = current.latitudeDelta
        var longitudeDelta = current.longitudeDelta
        if clustered || latitudeDelta <= 0 {
            let ratio = current.latitudeDelta > 0 ? current.longitudeDelta / current.latitudeDelta : 1
            latitudeDelta = focusLatitudeDelta
            longitudeDelta = focusLatitudeDelta * max(ratio, 0.1)
        }
        return ItineraryMapWindow(
            latitude: point.latitude,
            longitude: point.longitude,
            latitudeDelta: latitudeDelta,
            longitudeDelta: longitudeDelta
        )
    }

    /// 縮放和平移要跨過一階才重畫，避免每個小動作都拆掉全部地標。
    static func quantized(_ window: ItineraryMapWindow) -> ItineraryMapWindow {
        let delta = max(window.latitudeDelta, 1e-6)
        let zoom = (log2(delta) * 2).rounded() / 2
        let latitudeDelta = pow(2, zoom)
        let step = max(latitudeDelta * 0.25, 0.0004)
        let longitudeZoom = (log2(max(window.longitudeDelta, 1e-6)) * 2).rounded() / 2
        return ItineraryMapWindow(
            latitude: (window.latitude / step).rounded() * step,
            longitude: (window.longitude / step).rounded() * step,
            latitudeDelta: latitudeDelta,
            longitudeDelta: pow(2, longitudeZoom)
        )
    }

    /// 地標要不要重畫的鍵。縮放分階會把收數字的門檻前後放在同一階，所以另外帶上「現在收不收」。
    static func annotationKey(revision: Int, selectedID: UUID?, window: ItineraryMapWindow) -> String {
        let clusters = clustersPins(latitudeDelta: window.latitudeDelta)
        return "\(revision)#\(selectedID?.uuidString ?? "")#\(clusters ? "c" : "p")#\(quantized(window))"
    }

    /// 幾乎疊在一起的點（相距 `stackMeters` 內）分成一疊一疊。
    /// 格子寬度照緯度縮放，再看隔壁格，剛好跨在格線兩邊的也會在同一疊。
    static func stackGroups(points: [(latitude: Double, longitude: Double)]) -> [[Int]] {
        guard !points.isEmpty else { return [] }
        let metersPerDegree = 111_000.0
        func cell(_ point: (latitude: Double, longitude: Double)) -> (Int, Int) {
            let scale = max(cos(point.latitude * .pi / 180), 0.01)
            return (
                Int((point.latitude * metersPerDegree / stackMeters).rounded(.down)),
                Int((point.longitude * metersPerDegree * scale / stackMeters).rounded(.down))
            )
        }
        struct Cell: Hashable { var y: Int; var x: Int }
        var cells: [Cell: [Int]] = [:]
        for (index, point) in points.enumerated() {
            let (y, x) = cell(point)
            cells[Cell(y: y, x: x), default: []].append(index)
        }
        var parent = Array(points.indices)
        func root(_ index: Int) -> Int {
            var current = index
            while parent[current] != current {
                parent[current] = parent[parent[current]]
                current = parent[current]
            }
            return current
        }
        for (index, point) in points.enumerated() {
            let (y, x) = cell(point)
            for dy in -1...1 {
                for dx in -1...1 {
                    guard let neighbours = cells[Cell(y: y + dy, x: x + dx)] else { continue }
                    for other in neighbours where other > index {
                        let meters = ItineraryRoute.distanceMeters(
                            from: (point.latitude, point.longitude),
                            to: (points[other].latitude, points[other].longitude)
                        )
                        guard meters <= stackMeters else { continue }
                        let a = root(index)
                        let b = root(other)
                        if a != b { parent[max(a, b)] = min(a, b) }
                    }
                }
            }
        }
        var groups: [Int: [Int]] = [:]
        var order: [Int] = []
        for index in points.indices {
            let key = root(index)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(index)
        }
        return order.compactMap { groups[$0] }
    }

    /// 遠看用格子把重疊的點收成數字。不用系統地圖的合併，那個在點照片拉近時會當掉。
    static func clusterCellDegrees(latitudeDelta: Double) -> Double {
        max(latitudeDelta / 8, 0.0015)
    }

    static func clusterGroups(
        points: [(latitude: Double, longitude: Double)],
        latitudeDelta: Double
    ) -> [[Int]] {
        guard !points.isEmpty else { return [] }
        guard clustersPins(latitudeDelta: latitudeDelta) else {
            return points.indices.map { [$0] }
        }
        let cell = clusterCellDegrees(latitudeDelta: latitudeDelta)
        var buckets: [String: [Int]] = [:]
        var order: [String] = []
        for (index, point) in points.enumerated() {
            let key = "\(Int((point.latitude / cell).rounded())):\(Int((point.longitude / cell).rounded()))"
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(index)
        }
        return order.compactMap { buckets[$0] }
    }

    static func spreadOffsets(count: Int) -> [CGPoint] {
        guard count > 1 else { return [.zero] }
        let radius = 24 + CGFloat(count) * 3.2
        return (0..<count).map { index in
            let angle = (Double(index) / Double(count)) * 2 * Double.pi - Double.pi / 2
            return CGPoint(x: CGFloat(cos(angle)) * radius, y: CGFloat(sin(angle)) * radius)
        }
    }

    static func region(fitting points: [(latitude: Double, longitude: Double)]) -> FittedMapRegion? {
        guard let first = points.first else { return nil }
        var minLat = first.latitude
        var maxLat = first.latitude
        var minLon = first.longitude
        var maxLon = first.longitude
        for point in points.dropFirst() {
            minLat = min(minLat, point.latitude)
            maxLat = max(maxLat, point.latitude)
            minLon = min(minLon, point.longitude)
            maxLon = max(maxLon, point.longitude)
        }
        let latSpan = maxLat - minLat
        let lonSpan = maxLon - minLon
        if points.count == 1 || (latSpan < 1e-7 && lonSpan < 1e-7) {
            return region(focusing: first)
        }
        return FittedMapRegion(
            latitude: (minLat + maxLat) / 2,
            longitude: (minLon + maxLon) / 2,
            latitudeDelta: max(latSpan * padding, minDelta),
            longitudeDelta: max(lonSpan * padding, minDelta)
        )
    }

    /// 留給氣泡的邊。地標離邊太近，MapKit 開氣泡時會自己捲動地圖。
    static let calloutMargin: CGFloat = 48

    /// 程式選取地標前先看：它在畫面裡、離邊夠遠，選起來不會捲動地圖。
    /// 只有使用者拖、縮放、旋轉，或明確要求（進行程、從清單選、點數字、看上一段／下一段）才動鏡頭。
    static func canSelectWithoutScrolling(pinAt point: CGPoint, in bounds: CGRect) -> Bool {
        guard bounds.width > 0, bounds.height > 0, point.x.isFinite, point.y.isFinite else { return false }
        let margin = min(calloutMargin, bounds.width / 4, bounds.height / 4)
        return bounds.insetBy(dx: margin, dy: margin).contains(point)
    }

    /// 點數字要拉到哪：以那幾張的範圍為中心、剛好放下它們。
    /// 範圍再小也至少拉到街道（`focusLatitudeDelta`），這時一定不再收數字，同一點的會攤開。
    static func countZoomRegion(fitting points: [(latitude: Double, longitude: Double)]) -> FittedMapRegion? {
        guard let first = points.first else { return nil }
        var minLat = first.latitude
        var maxLat = first.latitude
        var minLon = first.longitude
        var maxLon = first.longitude
        for point in points.dropFirst() {
            minLat = min(minLat, point.latitude)
            maxLat = max(maxLat, point.latitude)
            minLon = min(minLon, point.longitude)
            maxLon = max(maxLon, point.longitude)
        }
        return FittedMapRegion(
            latitude: (minLat + maxLat) / 2,
            longitude: (minLon + maxLon) / 2,
            latitudeDelta: max((maxLat - minLat) * padding, focusLatitudeDelta),
            longitudeDelta: max((maxLon - minLon) * padding, focusLatitudeDelta)
        )
    }

    static func region(focusing point: (latitude: Double, longitude: Double)) -> FittedMapRegion {
        FittedMapRegion(
            latitude: point.latitude,
            longitude: point.longitude,
            latitudeDelta: singleFocusDelta,
            longitudeDelta: singleFocusDelta
        )
    }
}

/// 地圖上雙擊落在哪裡、要做什麼。
enum ItineraryMapDoubleClick: Equatable {
    /// 點過數字、正在拉近時的第二下：沿用那次拉近，不選拆開後剛好在游標下的那張。
    case continueCountZoom
    /// 雙擊照片／影片：選起來，下方清單捲到它並接手鍵盤。地圖不動。
    case revealPin(UUID)
    /// 雙擊數字：拉近到它的成員。
    case zoomCount
    /// 空白處：交給地圖照常在游標處放大。
    case mapZoom

    enum Hit: Equatable {
        case pin(UUID)
        case count
        case empty
    }

    static func resolve(hit: Hit, insideCountZoom: Bool) -> ItineraryMapDoubleClick {
        if insideCountZoom { return .continueCountZoom }
        switch hit {
        case .pin(let id): return .revealPin(id)
        case .count: return .zoomCount
        case .empty: return .mapZoom
        }
    }

    /// 我們自己接（地圖內建的雙擊放大就不動）；空白處才交給地圖。
    var handledByUs: Bool { self != .mapZoom }
}

/// 從地圖要清單捲到某一支。被搜尋或篩選藏起來的不捲，改提示。
enum GridRevealPolicy: Equatable {
    case reveal
    case hiddenByFilter

    static func decide(id: UUID, visibleIDs: [UUID]) -> GridRevealPolicy {
        visibleIDs.contains(id) ? .reveal : .hiddenByFilter
    }
}

struct GridRevealRequest: Equatable {
    var footageID: UUID
    var token = UUID()
}
