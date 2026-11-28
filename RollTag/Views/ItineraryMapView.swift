import MapKit
import SwiftUI

struct ItineraryMapPin: Identifiable, Equatable, Hashable {
    var id: UUID
    var warehouseID: UUID
    var relativePath: String
    var filename: String
    var mediaKind: MediaKind
    var capturedAt: Date?
    var timeText: String?
    var latitude: Double
    var longitude: Double
    var selected: Bool
    var guessed: Bool

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var shortName: String {
        (filename as NSString).deletingPathExtension
    }
}

struct ItineraryMapView: View {
    @Bindable var model: AppModel
    @State private var cameraToken = UUID()
    @State private var cameraRegion: FittedMapRegion?
    @State private var focusRequest: ItineraryMapFocusRequest?

    var body: some View {
        ZStack(alignment: .top) {
            ItineraryNativeMapView(
                pins: model.itineraryMapPins,
                segments: model.itineraryRouteSegments,
                revision: model.itineraryMapRevision,
                focusRequest: focusRequest,
                selectedID: model.focusedFootageID,
                isPinning: model.isPinningItineraryLocation,
                camera: cameraRegion,
                cameraToken: cameraToken,
                warehouseRoot: currentWarehouseRoot,
                onSelect: { model.selectItineraryPin($0) },
                onCamera: { model.rememberItineraryMapRegion($0) },
                onPinAt: { model.placeItineraryLocation(latitude: $0.latitude, longitude: $0.longitude) },
                onReveal: { model.revealFootageInGrid($0) }
            )

            if model.isPinningItineraryLocation {
                banner(String(localized: "itinerary.pin.hint"))
            } else if model.itineraryMapPins.isEmpty {
                banner(String(localized: "itinerary.map.empty"))
            }
        }
        .onAppear {
            applyRestoredCamera()
        }
        .onDisappear {
            if case .itinerary(let warehouseID, let itineraryID) = model.sidebarSelection {
                model.persistItineraryMapRegion(warehouseID: warehouseID, itineraryID: itineraryID)
            }
        }
        .onChange(of: model.currentItinerary?.id) { _, _ in
            applyRestoredCamera()
        }
        .onChange(of: model.focusedFootageID) { _, id in
            // 在地圖上點的那支本來就看得到，鏡頭不動。從清單選的才請地圖帶過去。
            if model.itineraryMapSelectionFromMap {
                model.itineraryMapSelectionFromMap = false
                return
            }
            guard let id else { return }
            focusRequest = ItineraryMapFocusRequest(footageID: id)
        }
        .onChange(of: model.itineraryMapFocusToken) { _, _ in
            guard let region = model.itineraryMapFocusRegion else { return }
            cameraRegion = region
            cameraToken = UUID()
        }
    }

    private var currentWarehouseRoot: URL? {
        guard case .itinerary(let warehouseID, _) = model.sidebarSelection else { return nil }
        return model.warehouses.first(where: { $0.id == warehouseID })?.preference.url
    }

    private func banner(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(12)
    }

    private func applyRestoredCamera() {
        let fit = ItineraryMapCamera.region(fitting: model.itineraryFitCoordinates)
        // ⌘T 對調時新地圖可能比舊的先出現，舊的還沒把最後的位置存起來；這趟的草稿比較新，先用它。
        let itineraryID = model.currentItinerary?.id
        let saved = model.itineraryMapRegionDraft(for: itineraryID) ?? model.currentItinerary?.savedMapRegion
        if let saved, saved.isPlausible(forContent: fit) {
            cameraRegion = saved
        } else {
            cameraRegion = fit
        }
        cameraToken = UUID()
    }
}

private struct ItineraryNativeMapView: NSViewRepresentable {
    var pins: [ItineraryMapPin]
    var segments: [ItineraryRoute.Segment]
    var revision: Int
    var focusRequest: ItineraryMapFocusRequest?
    var selectedID: UUID?
    var isPinning: Bool
    var camera: FittedMapRegion?
    var cameraToken: UUID
    var warehouseRoot: URL?
    var onSelect: (UUID) -> Void
    var onCamera: (FittedMapRegion) -> Void
    var onPinAt: (CLLocationCoordinate2D) -> Void
    var onReveal: (UUID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.isPitchEnabled = false
        map.isRotateEnabled = true
        map.isZoomEnabled = true
        map.isScrollEnabled = true
        map.showsCompass = true
        map.showsScale = true
        map.showsZoomControls = true
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: Coordinator.pinReuse)
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: Coordinator.clusterReuse)
        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinOnMap(_:)))
        click.delegate = context.coordinator
        map.addGestureRecognizer(click)
        // 雙擊數字或照片／影片：自己接，地圖內建的雙擊放大要等這個失敗才動（見 shouldBeRequiredToFailBy）。
        // 空白處雙擊這個不接，地圖照常放大。
        let mapDoubleClick = NSClickGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.doubleClickOnMap(_:))
        )
        mapDoubleClick.numberOfClicksRequired = 2
        mapDoubleClick.delegate = context.coordinator
        map.addGestureRecognizer(mapDoubleClick)
        context.coordinator.mapDoubleClick = mapDoubleClick
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(map)
    }

    final class Coordinator: NSObject, MKMapViewDelegate, NSGestureRecognizerDelegate {
        static let pinReuse = "rolltag.itinerary.pin"
        static let clusterReuse = "rolltag.itinerary.cluster"
        static let navy = NSColor(red: 0.07, green: 0.20, blue: 0.45, alpha: 1)

        var parent: ItineraryNativeMapView
        private var appliedRevision: Int?
        private var appliedFocus: UUID?
        /// 目前在地圖上的地標，用穩定的鍵記著。畫面移動時只加減差異，留著的不重建。
        private var shownAnnotations: [String: MKAnnotation] = [:]
        private var appliedCameraToken: UUID?
        private var settingRegion = false
        /// 程式自己選的那一支。只有這一支的 didSelect 不回報；MapKit 沒呼叫 didSelect 也不會卡住下一次點擊。
        private var programmaticSelectionID: UUID?
        private var annotationKey = ""
        private var pinsByID: [UUID: ItineraryMapPin] = [:]
        private var refreshingAnnotations = false
        private var lastSpreadSelection: UUID?
        weak var mapDoubleClick: NSClickGestureRecognizer?
        /// 剛點數字拉近：目標範圍，以及多久內的第二下點擊算同一次雙擊。
        private var countZoom: (target: FittedMapRegion, until: Date)?

        init(_ parent: ItineraryNativeMapView) {
            self.parent = parent
        }

        func sync(_ map: MKMapView) {
            if appliedRevision != parent.revision {
                appliedRevision = parent.revision
                annotationKey = ""
                pinsByID = Dictionary(parent.pins.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let stale = Array(shownAnnotations.values)
                if !stale.isEmpty { map.removeAnnotations(stale) }
                shownAnnotations = [:]
                map.removeOverlays(map.overlays)
                map.addOverlays(parent.segments.compactMap(Self.polyline(from:)))
            }
            refreshAnnotations(on: map, window: displayWindow(on: map))
            if appliedCameraToken != parent.cameraToken {
                appliedCameraToken = parent.cameraToken
                if let camera = parent.camera, camera.isUsable {
                    settingRegion = true
                    map.setRegion(
                        MKCoordinateRegion(
                            center: CLLocationCoordinate2D(latitude: camera.latitude, longitude: camera.longitude),
                            span: MKCoordinateSpan(
                                latitudeDelta: camera.latitudeDelta,
                                longitudeDelta: camera.longitudeDelta
                            )
                        ),
                        animated: false
                    )
                } else if !parent.pins.isEmpty {
                    settingRegion = true
                    let shown = map.annotations.filter { $0 is ItineraryPointAnnotation || $0 is ItineraryCountAnnotation }
                    map.showAnnotations(shown, animated: false)
                }
            }
            if let request = parent.focusRequest, appliedFocus != request.token {
                appliedFocus = request.token
                focus(on: request.footageID, map: map)
            }
            syncSelection(on: map)
            if lastSpreadSelection != parent.selectedID {
                lastSpreadSelection = parent.selectedID
                spreadStackedPins(on: map)
            }
        }

        /// 從清單選到一支：已經單獨看得到就不動；被收在數字裡就拉近到拆開；不在畫面裡就平移過去，縮放不變。
        private func focus(on id: UUID, map: MKMapView) {
            guard let pin = pinsByID[id] else { return }
            let region = map.region
            let current = ItineraryMapWindow(
                latitude: region.center.latitude,
                longitude: region.center.longitude,
                latitudeDelta: region.span.latitudeDelta,
                longitudeDelta: region.span.longitudeDelta
            )
            guard let target = ItineraryMapCamera.focusWindow(
                for: (pin.latitude, pin.longitude),
                current: current
            ) else { return }
            map.setRegion(
                MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude),
                    span: MKCoordinateSpan(latitudeDelta: target.latitudeDelta, longitudeDelta: target.longitudeDelta)
                ),
                animated: true
            )
        }

        /// 地圖上的選取跟著資料走，但絕不移動鏡頭：選到的那張不在畫面裡就先不選（資料裡仍是選取），
        /// 拖回看得到時再選。MapKit 選取畫面外的地標會捲動地圖去露出氣泡，拖走後就會被拉回來。
        private func syncSelection(on map: MKMapView) {
            let current = (map.selectedAnnotations.first as? ItineraryPointAnnotation)?.footageID
            guard current != parent.selectedID else { return }
            if let id = parent.selectedID,
               let annotation = map.annotations.compactMap({ $0 as? ItineraryPointAnnotation }).first(where: { $0.footageID == id }) {
                selectWithoutMoving(annotation, on: map, animated: true)
            } else if current != nil {
                programmaticSelectionID = nil
                map.deselectAnnotation(map.selectedAnnotations.first, animated: false)
            }
        }

        /// 選取的那張還沒在地圖上選起來、而且已經在畫面裡，就選起來（不動鏡頭）。
        private func reselectIfVisible(on map: MKMapView) {
            guard let id = parent.selectedID,
                  let annotation = shownAnnotations["p:\(id.uuidString)"] as? ItineraryPointAnnotation,
                  !map.selectedAnnotations.contains(where: { $0 === annotation })
            else { return }
            selectWithoutMoving(annotation, on: map, animated: false)
        }

        private func selectWithoutMoving(_ annotation: ItineraryPointAnnotation, on map: MKMapView, animated: Bool) {
            let point = map.convert(annotation.coordinate, toPointTo: map)
            guard ItineraryMapCamera.canSelectWithoutScrolling(pinAt: point, in: map.bounds) else { return }
            programmaticSelectionID = annotation.footageID
            map.selectAnnotation(annotation, animated: animated)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }
            if let count = annotation as? ItineraryCountAnnotation {
                let view = mapView.dequeueReusableAnnotationView(
                    withIdentifier: Self.clusterReuse,
                    for: annotation
                ) as! MKMarkerAnnotationView
                view.markerTintColor = Self.navy
                view.glyphText = "\(count.count)"
                view.canShowCallout = false
                view.displayPriority = .required
                view.clusteringIdentifier = nil
                view.centerOffset = .zero
                view.zPriority = .defaultUnselected
                return view
            }
            let pin = annotation as? ItineraryPointAnnotation
            let view = mapView.dequeueReusableAnnotationView(
                withIdentifier: Self.pinReuse,
                for: annotation
            ) as! MKMarkerAnnotationView
            view.annotation = annotation
            view.markerTintColor = pin?.guessed == true ? .systemOrange : Self.navy
            view.glyphImage = NSImage(
                systemSymbolName: pin?.mediaKind == .video ? "video.fill" : "photo",
                accessibilityDescription: nil
            )
            view.clusteringIdentifier = nil
            view.canShowCallout = true
            view.titleVisibility = .visible
            view.subtitleVisibility = .adaptive
            view.displayPriority = .required
            view.leftCalloutAccessoryView = nil
            // 重用的地標可能還帶著上一次攤開的位移，先歸零；要攤開的由 didAdd 重新排。
            view.centerOffset = .zero
            view.zPriority = .defaultUnselected
            return view
        }

        /// 新加上的地標這時才有畫面，疊在一起的要在這裡攤開，不用等下一次重畫。
        func mapView(_ mapView: MKMapView, didAdd views: [MKAnnotationView]) {
            guard views.contains(where: { $0.annotation is ItineraryPointAnnotation }) else { return }
            spreadStackedPins(on: mapView)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = Self.navy.withAlphaComponent(0.85)
            renderer.lineWidth = 2.4
            renderer.lineDashPattern = [8, 6]
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let count = view.annotation as? ItineraryCountAnnotation {
                mapView.deselectAnnotation(count, animated: false)
                zoom(to: count, on: mapView)
                return
            }
            guard let pin = view.annotation as? ItineraryPointAnnotation else { return }
            if programmaticSelectionID == pin.footageID {
                programmaticSelectionID = nil
            } else if isInsideCountDoubleClick {
                // 雙擊數字的第二下：拆開後剛好在游標下的那張不算點到。
                mapView.deselectAnnotation(pin, animated: false)
                return
            } else {
                programmaticSelectionID = nil
                parent.onSelect(pin.footageID)
            }
            attachCallout(for: pin, on: mapView)
        }

        private var isInsideCountDoubleClick: Bool {
            guard let countZoom else { return false }
            return Date() < countZoom.until
        }

        /// 點或雙擊數字：拉近到剛好放下這個數字裡的那幾張，以它們為中心；都在同一點就拉到街道拆開。
        /// 動畫停下來才換成拆開的地標；這個位置也會記住。
        private func zoom(to count: ItineraryCountAnnotation, on map: MKMapView) {
            let members = parent.pins.filter { count.memberIDs.contains($0.id) }
            guard let target = ItineraryMapCamera.countZoomRegion(
                fitting: members.map { ($0.latitude, $0.longitude) }
            ) else { return }
            apply(countZoom: target, on: map)
        }

        private func apply(countZoom target: FittedMapRegion, on map: MKMapView) {
            countZoom = (target, Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.35))
            map.setRegion(
                MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude),
                    span: MKCoordinateSpan(latitudeDelta: target.latitudeDelta, longitudeDelta: target.longitudeDelta)
                ),
                animated: true
            )
        }

        /// 游標下是哪一個地標。先問 AppKit 實際點到哪個畫面（攤開的位移也算），找不到再比外框。
        private func annotation(at point: CGPoint, on map: MKMapView) -> MKAnnotation? {
            if let superview = map.superview {
                var view = map.hitTest(map.convert(point, to: superview))
                while let current = view, current !== map {
                    if let annotationView = current as? MKAnnotationView,
                       let annotation = annotationView.annotation,
                       annotation is ItineraryPointAnnotation || annotation is ItineraryCountAnnotation {
                        return annotation
                    }
                    view = current.superview
                }
            }
            for annotation in map.annotations
            where annotation is ItineraryPointAnnotation || annotation is ItineraryCountAnnotation {
                guard let view = map.view(for: annotation) else { continue }
                if view.convert(view.bounds, to: map).insetBy(dx: -4, dy: -4).contains(point) {
                    return annotation
                }
            }
            return nil
        }

        private func doubleClickAction(at point: CGPoint, on map: MKMapView) -> (ItineraryMapDoubleClick, MKAnnotation?) {
            let target = annotation(at: point, on: map)
            let hit: ItineraryMapDoubleClick.Hit
            if let pin = target as? ItineraryPointAnnotation {
                hit = .pin(pin.footageID)
            } else if target is ItineraryCountAnnotation {
                hit = .count
            } else {
                hit = .empty
            }
            return (ItineraryMapDoubleClick.resolve(hit: hit, insideCountZoom: isInsideCountDoubleClick), target)
        }

        /// 雙擊數字：照成員拉近，不讓地圖在游標處再放大一倍；第一下可能讓動畫停在半路，再設一次同一個目標。
        /// 雙擊照片／影片：已在第一下選起來，這裡請下方清單捲到它、接手鍵盤。地圖不動。
        @objc func doubleClickOnMap(_ gesture: NSClickGestureRecognizer) {
            guard let map = gesture.view as? MKMapView else { return }
            let (action, target) = doubleClickAction(at: gesture.location(in: map), on: map)
            switch action {
            case .continueCountZoom:
                if let countZoom { apply(countZoom: countZoom.target, on: map) }
            case .zoomCount:
                if let count = target as? ItineraryCountAnnotation { zoom(to: count, on: map) }
            case .revealPin(let id):
                parent.onReveal(id)
            case .mapZoom:
                break
            }
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if settingRegion {
                settingRegion = false
            } else {
                let region = mapView.region
                parent.onCamera(
                    FittedMapRegion(
                        latitude: region.center.latitude,
                        longitude: region.center.longitude,
                        latitudeDelta: region.span.latitudeDelta,
                        longitudeDelta: region.span.longitudeDelta
                    )
                )
            }
            guard !refreshingAnnotations else { return }
            let window = ItineraryMapWindow(
                latitude: mapView.region.center.latitude,
                longitude: mapView.region.center.longitude,
                latitudeDelta: mapView.region.span.latitudeDelta,
                longitudeDelta: mapView.region.span.longitudeDelta
            )
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView else { return }
                self.refreshAnnotations(on: mapView, window: window)
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
            if gestureRecognizer === mapDoubleClick {
                // 空白處雙擊不接，交給地圖照常在游標處放大。
                guard let map = gestureRecognizer.view as? MKMapView else { return false }
                return doubleClickAction(at: gestureRecognizer.location(in: map), on: map).0.handledByUs
            }
            return parent.isPinning
        }

        /// 地圖內建的雙擊放大要等「雙擊地標」失敗才動。
        func gestureRecognizer(
            _ gestureRecognizer: NSGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: NSGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === mapDoubleClick,
                  let other = otherGestureRecognizer as? NSClickGestureRecognizer
            else { return false }
            return other !== mapDoubleClick && other.numberOfClicksRequired == 2
        }

        @objc func pinOnMap(_ gesture: NSClickGestureRecognizer) {
            guard parent.isPinning, let map = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: map)
            parent.onPinAt(map.convert(point, toCoordinateFrom: map))
        }

        private func attachCallout(for pin: ItineraryPointAnnotation, on map: MKMapView) {
            guard pin.mediaKind != .audio, let root = parent.warehouseRoot else { return }
            let footageID = pin.footageID
            let relativePath = pin.relativePath
            let kind = pin.mediaKind
            Task {
                let source = root.appendingPathComponent(relativePath)
                let thumbURL = ThumbnailService.thumbnailFileURL(warehouseRoot: root, footageID: footageID)
                let image: NSImage?
                if kind == .image {
                    image = await ThumbnailService.ensureImageThumbnail(
                        source: source,
                        thumbnailURL: thumbURL,
                        maxEdge: 192,
                        allowCreate: !ThumbnailService.deferGeneration
                    )
                } else {
                    image = await ThumbnailService.ensureVideoThumbnail(
                        source: source,
                        thumbnailURL: thumbURL,
                        maxEdge: 192,
                        allowCreate: !ThumbnailService.deferGeneration
                    )
                }
                await MainActor.run {
                    guard let image,
                          let annotation = map.annotations.compactMap({ $0 as? ItineraryPointAnnotation })
                            .first(where: { $0.footageID == footageID }),
                          let view = map.view(for: annotation)
                    else { return }
                    let preview = NSImageView(image: image)
                    preview.imageScaling = .scaleProportionallyUpOrDown
                    preview.frame = NSRect(x: 0, y: 0, width: 72, height: 54)
                    view.leftCalloutAccessoryView = preview
                }
            }
        }

        private func displayWindow(on map: MKMapView) -> ItineraryMapWindow {
            if let camera = parent.camera, camera.isUsable, appliedCameraToken != parent.cameraToken {
                return ItineraryMapWindow(
                    latitude: camera.latitude,
                    longitude: camera.longitude,
                    latitudeDelta: camera.latitudeDelta,
                    longitudeDelta: camera.longitudeDelta
                )
            }
            return ItineraryMapWindow(
                latitude: map.region.center.latitude,
                longitude: map.region.center.longitude,
                latitudeDelta: map.region.span.latitudeDelta,
                longitudeDelta: map.region.span.longitudeDelta
            )
        }

        private func refreshAnnotations(on map: MKMapView, window: ItineraryMapWindow) {
            let key = ItineraryMapCamera.annotationKey(
                revision: parent.revision,
                selectedID: parent.selectedID,
                window: window
            )
            guard key != annotationKey else {
                reselectIfVisible(on: map)
                return
            }
            annotationKey = key
            refreshingAnnotations = true
            defer { refreshingAnnotations = false }
            let wanted = annotations(in: window)
            var next: [String: MKAnnotation] = [:]
            var added: [MKAnnotation] = []
            for (annotationKey, make) in wanted {
                if let kept = shownAnnotations[annotationKey] {
                    next[annotationKey] = kept
                } else {
                    let annotation = make()
                    next[annotationKey] = annotation
                    added.append(annotation)
                }
            }
            let removed = shownAnnotations.compactMap { next[$0.key] == nil ? $0.value : nil }
            shownAnnotations = next
            if !removed.isEmpty { map.removeAnnotations(removed) }
            if !added.isEmpty { map.addAnnotations(added) }
            lastSpreadSelection = parent.selectedID
            spreadStackedPins(on: map)
            reselectIfVisible(on: map)
        }

        private func annotations(in window: ItineraryMapWindow) -> [(String, () -> MKAnnotation)] {
            let visible = parent.pins.filter {
                window.contains(latitude: $0.latitude, longitude: $0.longitude, pad: ItineraryMapCamera.windowPad)
                    || $0.id == parent.selectedID
            }
            let groups = ItineraryMapCamera.clusterGroups(
                points: visible.map { ($0.latitude, $0.longitude) },
                latitudeDelta: window.latitudeDelta
            )
            return groups.map { indexes in
                let members = indexes.map { visible[$0] }
                if members.count == 1, let pin = members.first {
                    return ("p:\(pin.id.uuidString)", { ItineraryPointAnnotation(pin: pin) })
                }
                let latitude = members.map(\.latitude).reduce(0, +) / Double(members.count)
                let longitude = members.map(\.longitude).reduce(0, +) / Double(members.count)
                var hasher = Hasher()
                for id in members.map(\.id).sorted(by: { $0.uuidString < $1.uuidString }) {
                    hasher.combine(id)
                }
                return ("c:\(members.count):\(hasher.finalize())", {
                    ItineraryCountAnnotation(
                        latitude: latitude,
                        longitude: longitude,
                        memberIDs: members.map(\.id)
                    )
                })
            }
        }

        private func spreadStackedPins(on map: MKMapView) {
            let pins = map.annotations.compactMap { $0 as? ItineraryPointAnnotation }
            guard !pins.isEmpty else { return }
            let groups = ItineraryMapCamera.stackGroups(
                points: pins.map { ($0.coordinate.latitude, $0.coordinate.longitude) }
            )
            for indexes in groups {
                var ordered = indexes.map { pins[$0] }
                if let selected = ordered.firstIndex(where: { $0.footageID == parent.selectedID }), selected != 0 {
                    ordered.swapAt(0, selected)
                }
                let offsets = ItineraryMapCamera.spreadOffsets(count: ordered.count)
                for (index, member) in ordered.enumerated() {
                    guard let view = map.view(for: member) else { continue }
                    if view.centerOffset != offsets[index] { view.centerOffset = offsets[index] }
                    let priority: MKAnnotationViewZPriority = ordered.count > 1 && member.footageID == parent.selectedID
                        ? .defaultSelected
                        : .defaultUnselected
                    if view.zPriority != priority { view.zPriority = priority }
                }
            }
        }

        private static func polyline(from segment: ItineraryRoute.Segment) -> MKPolyline? {
            guard segment.points.count >= 2 else { return nil }
            var coordinates = segment.points.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            }
            return MKPolyline(coordinates: &coordinates, count: coordinates.count)
        }
    }
}

struct ItineraryMapFocusRequest: Equatable {
    var footageID: UUID
    var token = UUID()
}

private final class ItineraryCountAnnotation: MKPointAnnotation {
    let memberIDs: Set<UUID>
    let count: Int

    init(latitude: Double, longitude: Double, memberIDs: [UUID]) {
        self.memberIDs = Set(memberIDs)
        count = memberIDs.count
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

private final class ItineraryPointAnnotation: MKPointAnnotation {
    let footageID: UUID
    let guessed: Bool
    let mediaKind: MediaKind
    let relativePath: String

    init(pin: ItineraryMapPin) {
        footageID = pin.id
        guessed = pin.guessed
        mediaKind = pin.mediaKind
        relativePath = pin.relativePath
        super.init()
        coordinate = pin.coordinate
        title = pin.shortName
        subtitle = pin.timeText
    }
}
