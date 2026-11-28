import Foundation

enum ItineraryMapBuilder {
    static func pins(
        itinerary: ItineraryRecord,
        warehouse: WarehouseRuntime,
        preview: ItineraryGapPreview? = nil,
        context: ItineraryGuessContext? = nil
    ) -> [ItineraryMapPin] {
        let context = context ?? guessContext(itinerary: itinerary, warehouse: warehouse)
        return context.members.compactMap { footage in
            let guess = footage.captureMetadata.hasGPS ? nil : context.guess(for: footage)
            guard let coordinate = ItineraryBuilder.mapCoordinate(
                for: footage,
                guess: guess,
                preview: preview
            ) else {
                return nil
            }
            return ItineraryMapPin(
                id: footage.id,
                warehouseID: footage.warehouseID,
                relativePath: footage.relativePath,
                filename: footage.filename,
                mediaKind: footage.mediaKind,
                capturedAt: footage.capturedAt,
                timeText: cheapTimeText(footage.captureMetadata),
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                selected: false,
                guessed: coordinate.guessed
            )
        }
    }

    static func guessContext(itinerary: ItineraryRecord, warehouse: WarehouseRuntime) -> ItineraryGuessContext {
        ItineraryGuessContext(
            members: itinerary.memberIDs.compactMap { warehouse.footageByID[$0] },
            offsets: itinerary.source == .gpx ? warehouse.gpx.offsets : [:],
            fallbackGPX: fallbackGPX(itinerary: itinerary, warehouse: warehouse),
            declinedRetouchIDs: warehouse.declinedRetouchIDs
        )
    }

    static func sharedTrack(itinerary: ItineraryRecord, warehouse: WarehouseRuntime) -> GPXTrack? {
        let members = itinerary.memberIDs.compactMap { warehouse.footageByID[$0] }
        return ItineraryBuilder.guessTrack(members: members, fallbackGPX: fallbackGPX(itinerary: itinerary, warehouse: warehouse))
    }

    static func fallbackGPX(itinerary: ItineraryRecord, warehouse: WarehouseRuntime) -> GPXTrack? {
        guard itinerary.source == .gpx, let filename = itinerary.gpxFilename else { return nil }
        return warehouse.gpx.track(named: filename)?.track
    }

    private static func cheapTimeText(_ capture: MediaMetadataSnapshot) -> String? {
        if let local = capture.capturedAtLocal, !local.isEmpty, !capture.capturedAtHasTimeZone {
            return local.replacingOccurrences(of: "T", with: " ")
        }
        return nil
    }
}
