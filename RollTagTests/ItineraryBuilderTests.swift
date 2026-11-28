import XCTest
@testable import RollTag

final class ItineraryBuilderTests: XCTestCase {
    private let warehouse = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func testUniqueNameAddsNumberWhenTaken() {
        let existing = [
            ItineraryRecord(
                id: UUID(),
                name: "東京",
                source: .timeline,
                gpxFilename: nil,
                folder: "",
                memberIDs: [],
                pendingIDs: [],
                createdAt: t0
            )
        ]
        XCTAssertEqual(ItineraryBuilder.uniqueName("東京", existing: existing), "東京 2")
        XCTAssertEqual(ItineraryBuilder.uniqueName("大阪", existing: existing), "大阪")
    }

    func testTimelineUsesGPSAnchorsAndAsksNearbyFilesWithoutGPS() {
        var withGPS = clip(id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", relativePath: "tokyo/a.jpg")
        withGPS.capturedAt = t0
        withGPS.latitude = 35.6
        withGPS.longitude = 139.7
        withGPS.gpsSource = .header

        var laterGPS = clip(id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", relativePath: "tokyo/b.jpg")
        laterGPS.capturedAt = t0.addingTimeInterval(600)
        laterGPS.latitude = 35.7
        laterGPS.longitude = 139.8
        laterGPS.gpsSource = .header

        var nearby = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "tokyo/c.jpg")
        nearby.capturedAt = t0.addingTimeInterval(120)

        var far = clip(id: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE", relativePath: "tokyo/d.jpg")
        far.capturedAt = t0.addingTimeInterval(3 * 60 * 60)

        let record = ItineraryBuilder.buildTimeline(
            name: "東京",
            folder: "tokyo",
            footage: [withGPS, laterGPS, nearby, far]
        )
        XCTAssertEqual(record?.source, .timeline)
        XCTAssertEqual(Set(record?.memberIDs ?? []), [withGPS.id, laterGPS.id, nearby.id])
        XCTAssertEqual(record?.pendingIDs, [nearby.id])
    }

    func testGPXItineraryWritesMembersInSpanAndPendingJustOutside() {
        let track = GPXTrack(points: [
            GPXPoint(time: t0, latitude: 1, longitude: 2, altitude: nil),
            GPXPoint(time: t0.addingTimeInterval(120), latitude: 3, longitude: 4, altitude: nil),
        ])
        var inSpan = clip(id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", relativePath: "japan/a.jpg")
        inSpan.capturedAt = t0.addingTimeInterval(30)
        inSpan.latitude = 1.5
        inSpan.longitude = 2.5
        inSpan.gpsSource = .gpx

        var nearby = clip(id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", relativePath: "japan/b.jpg")
        nearby.capturedAt = t0.addingTimeInterval(120 + 10 * 60)

        var far = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "japan/c.jpg")
        far.capturedAt = t0.addingTimeInterval(3 * 60 * 60)

        let record = ItineraryBuilder.buildGPX(
            name: "walk",
            folder: "japan",
            filename: "walk.gpx",
            footage: [inSpan, nearby, far],
            track: track,
            assignments: ["japan": "walk.gpx"],
            offsets: [:]
        )
        XCTAssertEqual(record.source, .gpx)
        XCTAssertEqual(Set(record.memberIDs), [inSpan.id, nearby.id])
        XCTAssertEqual(record.pendingIDs, [nearby.id])
    }

    func testSuggestedPointStaysAtTheRestaurantStay() {
        let lunch = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/a.jpg",
            at: t0,
            latitude: 35.6699,
            longitude: 139.7048
        )
        let dessert = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "tokyo/b.jpg",
            at: t0.addingTimeInterval(1 * 3600 + 48 * 60),
            latitude: 35.6698,
            longitude: 139.7038
        )
        var video = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "tokyo/c.mp4")
        video.capturedAt = t0.addingTimeInterval(16 * 60)
        let guess = ItineraryBuilder.placeGuess(for: video, members: [lunch, dessert, video], offsets: [:])
        XCTAssertEqual(guess?.relation, .insideStay)
        XCTAssertEqual(guess?.point.latitude ?? 0, 35.67, accuracy: 0.01)
        XCTAssertEqual(guess?.point.longitude ?? 0, 139.70, accuracy: 0.01)
    }

    func testSuggestedPointIgnoresAirportSpikeBetweenRestaurantShots() {
        let lunch = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/a.jpg",
            at: t0,
            latitude: 35.6699,
            longitude: 139.7048
        )
        let spike = gpsClip(
            id: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
            path: "tokyo/spike.jpg",
            at: t0.addingTimeInterval(13 * 60),
            latitude: 42.775,
            longitude: 141.692
        )
        let dessert = gpsClip(
            id: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
            path: "tokyo/b.jpg",
            at: t0.addingTimeInterval(1 * 3600 + 48 * 60),
            latitude: 35.6698,
            longitude: 139.7038
        )
        var video = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "tokyo/c.mp4")
        video.capturedAt = t0.addingTimeInterval(16 * 60)
        let guess = ItineraryBuilder.placeGuess(for: video, members: [lunch, spike, dessert, video], offsets: [:])
        XCTAssertEqual(guess?.point.latitude ?? 0, 35.67, accuracy: 0.02)
        XCTAssertLessThan(guess?.point.latitude ?? 99, 40, "must not snap to New Chitose")
    }

    func testSuggestedPointDoesNotFollowAFlightPath() {
        let tokyo = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/a.jpg",
            at: t0,
            latitude: 35.6699,
            longitude: 139.7048
        )
        let chitose = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "hokkaido/b.jpg",
            at: t0.addingTimeInterval(2 * 3600),
            latitude: 42.775,
            longitude: 141.692
        )
        var video = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "tokyo/c.mp4")
        video.capturedAt = t0.addingTimeInterval(16 * 60)
        let guess = ItineraryBuilder.placeGuess(for: video, members: [tokyo, chitose, video], offsets: [:])
        XCTAssertEqual(guess?.relation, .insideStay)
        XCTAssertEqual(guess?.point.latitude ?? 0, 35.6699, accuracy: 0.0001)
    }

    func testGapBetweenStaysDefaultsToTheCloserStay() {
        let tokyo = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/a.jpg",
            at: t0,
            latitude: 35.6699,
            longitude: 139.7048
        )
        let chitose = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "hokkaido/b.jpg",
            at: t0.addingTimeInterval(3 * 3600),
            latitude: 42.775,
            longitude: 141.692
        )
        var nearerTokyo = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "gap/a.mp4")
        nearerTokyo.capturedAt = t0.addingTimeInterval(40 * 60)
        var nearerChitose = clip(id: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE", relativePath: "gap/b.mp4")
        nearerChitose.capturedAt = t0.addingTimeInterval(3 * 3600 - 40 * 60)
        let members = [tokyo, chitose, nearerTokyo, nearerChitose]
        let first = ItineraryBuilder.placeGuess(for: nearerTokyo, members: members, offsets: [:])
        XCTAssertEqual(first?.relation, .previousStay)
        XCTAssertEqual(first?.point.latitude ?? 0, 35.6699, accuracy: 0.0001)
        XCTAssertNotNil(first?.next)
        let second = ItineraryBuilder.placeGuess(for: nearerChitose, members: members, offsets: [:])
        XCTAssertEqual(second?.relation, .nextStay)
        XCTAssertEqual(second?.point.latitude ?? 0, 42.775, accuracy: 0.0001)
        XCTAssertNotNil(second?.previous)

        XCTAssertNil(ItineraryBuilder.mapCoordinate(for: nearerTokyo, guess: first, preview: nil))
        let previewed = ItineraryBuilder.mapCoordinate(
            for: nearerTokyo,
            guess: first,
            preview: ItineraryGapPreview(footageID: nearerTokyo.id, relation: .previousStay)
        )
        XCTAssertEqual(previewed?.latitude ?? 0, 35.6699, accuracy: 0.0001)
        XCTAssertEqual(previewed?.guessed, true)
        let otherStay = ItineraryBuilder.mapCoordinate(
            for: nearerTokyo,
            guess: first,
            preview: ItineraryGapPreview(footageID: nearerTokyo.id, relation: .nextStay)
        )
        XCTAssertEqual(otherStay?.latitude ?? 0, 42.775, accuracy: 0.0001)
    }

    func testHoursAfterLastStayStillOffersPreviousStay() {
        let chitose = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "hokkaido/a.jpg",
            at: t0,
            latitude: 42.775,
            longitude: 141.692
        )
        var later = clip()
        later.capturedAt = t0.addingTimeInterval(3 * 3600)
        let guess = ItineraryBuilder.placeGuess(for: later, members: [chitose, later], offsets: [:])
        XCTAssertEqual(guess?.relation, .previousStay)
        XCTAssertEqual(guess?.point.latitude ?? 0, 42.775, accuracy: 0.0001)
        XCTAssertNil(guess?.next)
    }

    func testPocket3FilenameClockAlignsToJapanGPSPhotos() {
        let lunch = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/IMG_4580.heic",
            at: Date(timeIntervalSince1970: 1_788_320_165),
            latitude: 35.6698,
            longitude: 139.7035
        )
        var lunchWithZone = lunch
        lunchWithZone.capturedAtLocal = "2026-09-02T12:36:05"
        lunchWithZone.capturedAtHasTimeZone = true

        let evening = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "hokkaido/IMG_0401.MOV",
            at: Date(timeIntervalSince1970: 1_788_351_744 + 24 * 60),
            latitude: 43.06,
            longitude: 141.35
        )
        var eveningWithZone = evening
        eveningWithZone.capturedAtLocal = "2026-09-02T21:46:24"
        eveningWithZone.capturedAtHasTimeZone = true

        var pocket = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "pocket3/DJI_20260902122224_0094_D.MP4")
        pocket.capturedAt = Date(timeIntervalSince1970: 1_788_351_744)
        pocket.capturedAtLocal = "2026-09-02T12:22:24"
        pocket.capturedAtHasTimeZone = false
        pocket.capturedAtSource = .djiFilename

        let guess = ItineraryBuilder.placeGuess(
            for: pocket,
            members: [lunchWithZone, eveningWithZone, pocket],
            offsets: [:]
        )
        XCTAssertEqual(guess?.relation, .insideStay)
        XCTAssertEqual(guess?.point.latitude ?? 0, 35.6698, accuracy: 0.0001)
        XCTAssertLessThan(guess?.point.latitude ?? 99, 40, "must not follow the unaligned clock to Sapporo")
    }

    func testEditedExportInheritsGPSFromLookalikeEarlierPhoto() {
        let original = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/IMG_4580.heic",
            at: t0,
            latitude: 35.6698,
            longitude: 139.7035
        )
        var originalHashed = original
        originalHashed.phash = String(repeating: "10", count: 32)

        var edited = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "export/lunch.jpg")
        edited.capturedAt = t0.addingTimeInterval(6 * 3600)
        edited.capturedAtSource = .fileDate
        edited.phash = String(repeating: "10", count: 32)

        let guess = ItineraryBuilder.placeGuess(for: edited, members: [originalHashed, edited], offsets: [:])
        XCTAssertEqual(guess?.relation, .editedCopy)
        XCTAssertEqual(guess?.editedFromID, originalHashed.id)
        XCTAssertEqual(guess?.point.latitude ?? 0, 35.6698, accuracy: 0.0001)

        var capture = edited.captureMetadata
        capture.latitude = guess?.point.latitude
        capture.longitude = guess?.point.longitude
        capture.gpsSource = .itinerary
        let applied = ItineraryBuilder.applyingOriginalCapture(originalHashed, to: capture)
        XCTAssertEqual(applied.capturedAt, t0)
        XCTAssertEqual(applied.capturedAtSource, .original)
        XCTAssertEqual(applied.latitude ?? 0, 35.6698, accuracy: 0.0001)
        XCTAssertEqual(TagAssignment.retouch.category, "style")
        XCTAssertEqual(TagAssignment.retouch.value, "retouch")
    }

    func testCameraOriginalNearAPhoneShotIsNotTakenForARetouch() {
        // ZV-E10 原檔拍海，跟早上手機拍的海指紋撞到；但五分鐘前手機剛在附近拍過，就放在那裡。
        var morningSea = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "phone/IMG_0001.heic",
            at: t0,
            latitude: 45.10,
            longitude: 141.00
        )
        morningSea.phash = String(repeating: "10", count: 32)
        var harbor = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "phone/IMG_0002.heic",
            at: t0.addingTimeInterval(3 * 3600),
            latitude: 45.40,
            longitude: 141.30
        )
        harbor.phash = String(repeating: "01", count: 32)
        // 檔名刻意不用 DSC，才測得到「別台附近有拍」這道檢查。
        var camera = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "zve10/sea.JPG")
        camera.capturedAt = t0.addingTimeInterval(3 * 3600 + 5 * 60)
        camera.phash = String(repeating: "10", count: 32)

        let members = [morningSea, harbor, camera]
        let context = ItineraryGuessContext(members: members, offsets: [:])
        XCTAssertNotNil(context.editedOriginal(for: camera), "fingerprints do collide")
        XCTAssertNil(context.retouchOriginal(for: camera))
        let guess = context.guess(for: camera)
        XCTAssertEqual(guess?.relation, .insideStay)
        XCTAssertNil(guess?.editedFromID)
        XCTAssertEqual(guess?.point.latitude ?? 0, 45.40, accuracy: 0.0001)
    }

    func testPhoneExportMidTripInTheSameFolderStillFindsItsOriginal() {
        // 禮文島：Linus/IMG_2749.JPG 是九小時後在手機上修的 IMG_2747，旁邊同資料夾剛拍的不擋。
        var original = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "Linus/IMG_2747.jpg",
            at: t0,
            latitude: 45.30,
            longitude: 141.05
        )
        original.phash = String(repeating: "10", count: 32)
        var later = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "Linus/IMG_2748.jpg",
            at: t0.addingTimeInterval(535 * 60),
            latitude: 45.45,
            longitude: 141.00
        )
        later.phash = String(repeating: "01", count: 32)
        var export = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "Linus/IMG_2749.JPG")
        export.capturedAt = t0.addingTimeInterval(540 * 60)
        // 跟原圖差 3 bit。
        export.phash = String(repeating: "10", count: 32).enumerated().map { index, bit in
            index == 1 || index == 3 || index == 5 ? "1" : String(bit)
        }.joined()

        let context = ItineraryGuessContext(members: [original, later, export], offsets: [:])
        XCTAssertNotNil(context.retouchOriginal(for: export))
        let guess = context.guess(for: export)
        XCTAssertEqual(guess?.relation, .editedCopy)
        XCTAssertEqual(guess?.editedFromID, original.id)
        XCTAssertEqual(guess?.point.latitude ?? 0, 45.30, accuracy: 0.0001)
    }

    func testCameraHIFIsNeverARetouchEvenWithoutANearbyPhoneShot() {
        // 禮文島 DSC02234.HIF：附近沒手機照，指紋撞到八天前的手機照片，也不是修圖。
        var phone = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "phone/IMG_0001.heic",
            at: t0,
            latitude: 43.06,
            longitude: 141.35
        )
        phone.phash = String(repeating: "10", count: 32)
        var camera = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "zve10/DSC02234.HIF")
        camera.capturedAt = t0.addingTimeInterval(8 * 24 * 3600)
        camera.phash = String(repeating: "10", count: 32)

        let context = ItineraryGuessContext(members: [phone, camera], offsets: [:])
        XCTAssertNil(context.editedOriginal(for: camera))
        XCTAssertNil(context.retouchOriginal(for: camera))
        XCTAssertNotEqual(context.guess(for: camera)?.relation, .editedCopy)
        XCTAssertTrue(ItineraryBuilder.membersAndPending(scoped: [phone, camera], offsets: [:]).pending.isEmpty)
    }

    func testCameraFileNamesAreNeverRetouches() {
        for name in ["DJI_0001.JPG", "dsc00042.jpg", "DSC_1234.JPG", "_DSC1234.JPG", "GOPR0001.JPG", "GX010001.MP4", "GH010001.MP4", "C0001.MP4"] {
            XCTAssertTrue(ItineraryBuilder.hasCameraFileName(name), name)
        }
        for name in ["IMG_2749.JPG", "lunch.jpg", "export_0001.jpg", "Cat.jpg", "C12.jpg"] {
            XCTAssertFalse(ItineraryBuilder.hasCameraFileName(name), name)
        }
        // Sony JPG 原檔，附近沒手機照、指紋撞到八天前的手機照片，也不是修圖。
        var phone = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "phone/IMG_0001.heic",
            at: t0,
            latitude: 43.06,
            longitude: 141.35
        )
        phone.phash = String(repeating: "10", count: 32)
        var camera = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "zve10/DSC02236.JPG")
        camera.capturedAt = t0.addingTimeInterval(8 * 24 * 3600)
        camera.phash = String(repeating: "10", count: 32)
        XCTAssertNil(ItineraryGuessContext(members: [phone, camera], offsets: [:]).retouchOriginal(for: camera))
    }

    func testAGPSSpikeFromAnotherFolderDoesNotBlockARetouch() {
        // 別台一張 GPS 亂跳（一分鐘跑到台灣）不算附近有拍，修圖照樣認得出來。
        let mid = t0.addingTimeInterval(540 * 60)
        var original = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "Linus/IMG_2747.jpg",
            at: t0,
            latitude: 45.30,
            longitude: 141.05
        )
        original.phash = String(repeating: "10", count: 32)
        var before = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "other/a.jpg",
            at: mid.addingTimeInterval(-40 * 60),
            latitude: 45.40,
            longitude: 141.00
        )
        before.phash = String(repeating: "01", count: 32)
        var spike = gpsClip(
            id: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCC1",
            path: "other/b.jpg",
            at: mid.addingTimeInterval(60),
            latitude: 25.40,
            longitude: 121.50
        )
        spike.phash = String(repeating: "01", count: 32)
        var after = gpsClip(
            id: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCC2",
            path: "other/c.jpg",
            at: mid.addingTimeInterval(40 * 60),
            latitude: 45.40,
            longitude: 141.00
        )
        after.phash = String(repeating: "01", count: 32)
        var export = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "Linus/IMG_2749.JPG")
        export.capturedAt = mid.addingTimeInterval(90)
        export.phash = String(repeating: "10", count: 32)

        let context = ItineraryGuessContext(members: [original, before, spike, after, export], offsets: [:])
        XCTAssertFalse(context.anchors.contains { $0.latitude == 25.40 }, "spike is cleaned")
        XCTAssertEqual(context.retouchOriginal(for: export)?.id, original.id)
        XCTAssertEqual(context.guess(for: export)?.relation, .editedCopy)
    }

    func testCameraOriginalFormatsAreListedOnce() {
        for path in ["a.HIF", "a.heif", "a.arw", "a.CR2", "a.cr3", "a.nef", "a.raf", "a.orf", "a.rw2", "a.srw", "a.pef"] {
            XCTAssertTrue(ItineraryBuilder.isCameraOriginalFormat(path), path)
        }
        for path in ["a.jpg", "a.JPEG", "a.png", "a.heic", "a.tif", "a.tiff", "a.dng", "a"] {
            XCTAssertFalse(ItineraryBuilder.isCameraOriginalFormat(path), path)
        }
    }

    func testDeclinedRetouchIsNoLongerPlacedAtTheOriginal() {
        var original = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/IMG_4580.heic",
            at: t0,
            latitude: 35.6698,
            longitude: 139.7035
        )
        original.phash = String(repeating: "10", count: 32)
        var edited = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "export/lunch.jpg")
        edited.capturedAt = t0.addingTimeInterval(6 * 3600)
        edited.phash = String(repeating: "10", count: 32)

        let declined = ItineraryBuilder.placeGuess(
            for: edited,
            members: [original, edited],
            offsets: [:],
            declinedRetouchIDs: [edited.id]
        )
        XCTAssertNotEqual(declined?.relation, .editedCopy)
        XCTAssertNil(declined?.editedFromID)

        var tagged = edited
        tagged.tags = [TagAssignment.retouch]
        XCTAssertNotEqual(
            ItineraryBuilder.placeGuess(for: tagged, members: [original, tagged], offsets: [:])?.relation,
            .editedCopy
        )
    }

    func testTimelineOnlyPullsInRetouchesTheUserHasNotDeclined() {
        var original = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "tokyo/IMG_4580.heic",
            at: t0,
            latitude: 35.6698,
            longitude: 139.7035
        )
        original.phash = String(repeating: "10", count: 32)
        var edited = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "tokyo/lunch.jpg")
        edited.capturedAt = t0.addingTimeInterval(6 * 3600)
        edited.phash = String(repeating: "10", count: 32)

        let kept = ItineraryBuilder.membersAndPending(scoped: [original, edited], offsets: [:])
        XCTAssertEqual(kept.pending, [edited.id])
        let declined = ItineraryBuilder.membersAndPending(
            scoped: [original, edited],
            offsets: [:],
            declinedRetouchIDs: [edited.id]
        )
        XCTAssertEqual(declined.members, [original.id])
        XCTAssertTrue(declined.pending.isEmpty)
    }

    func testRestoringPendingPutsClearedMembersBack() {
        let member = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
        let other = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
        let record = ItineraryRecord(
            id: UUID(),
            name: "東京",
            source: .timeline,
            gpxFilename: nil,
            folder: "",
            memberIDs: [member, other],
            pendingIDs: [other],
            createdAt: t0
        )
        let restored = ItineraryBuilder.restoringPending([record], clearedIDs: [member])
        XCTAssertEqual(Set(restored[0].pendingIDs), [member, other])
    }

    func testGuessTrackPrefersHeaderGPSOverGPXFilledAirport() {
        var restaurant = clip(id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", relativePath: "tokyo/a.jpg")
        restaurant.capturedAt = t0
        restaurant.latitude = 35.6699
        restaurant.longitude = 139.7048
        restaurant.gpsSource = .header

        var gpxAirport = clip(id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", relativePath: "tokyo/b.jpg")
        gpxAirport.capturedAt = t0.addingTimeInterval(600)
        gpxAirport.latitude = 42.775
        gpxAirport.longitude = 141.692
        gpxAirport.gpsSource = .gpx

        let track = ItineraryBuilder.guessTrack(members: [restaurant, gpxAirport], fallbackGPX: nil)
        XCTAssertEqual(track?.points.count, 1)
        XCTAssertEqual(track?.points.first?.latitude ?? 0, 35.6699, accuracy: 0.0001)
    }

    func testItineraryFilterShowsOnlyMembers() {
        let itineraryID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let member = clip(id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
        let outsider = clip(id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")
        let itineraries = [
            ItineraryRecord(
                id: itineraryID,
                name: "東京",
                source: .timeline,
                gpxFilename: nil,
                folder: "",
                memberIDs: [member.id],
                pendingIDs: [],
                createdAt: t0
            )
        ]
        let selection = SidebarSelection.itinerary(warehouse, itineraryID)
        XCTAssertTrue(
            FootageFilter.include(
                footage: member,
                isOnline: true,
                selection: selection,
                isDuplicate: false,
                itineraries: itineraries
            )
        )
        XCTAssertFalse(
            FootageFilter.include(
                footage: outsider,
                isOnline: true,
                selection: selection,
                isDuplicate: false,
                itineraries: itineraries
            )
        )
    }

    func testMapCoordinatePrefersStoredGPSThenGuess() {
        var stored = clip()
        stored.latitude = 25.0
        stored.longitude = 121.5
        let guess = GPXPoint(time: t0, latitude: 1, longitude: 2, altitude: nil)
        let fromStored = ItineraryBuilder.mapCoordinate(for: stored, suggested: guess)
        XCTAssertEqual(fromStored?.latitude, 25.0)
        XCTAssertEqual(fromStored?.longitude, 121.5)
        XCTAssertEqual(fromStored?.guessed, false)

        var pending = clip()
        let fromGuess = ItineraryBuilder.mapCoordinate(for: pending, suggested: guess)
        XCTAssertEqual(fromGuess?.latitude, 1)
        XCTAssertEqual(fromGuess?.longitude, 2)
        XCTAssertEqual(fromGuess?.guessed, true)
        XCTAssertNil(ItineraryBuilder.mapCoordinate(for: pending, suggested: nil))
    }

    func testCameraWithoutGPSFollowsThePhoneShotsTakenMinutesApart() {
        // 坐船時手機每幾分鐘拍一張，相機在兩張中間拍：放在兩張之間，不是二十分鐘前那一段。
        let harbor = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "phone/a.jpg",
            at: t0,
            latitude: 45.30,
            longitude: 141.05
        )
        let offshore = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "phone/b.jpg",
            at: t0.addingTimeInterval(10 * 60),
            latitude: 45.40,
            longitude: 141.05
        )
        var camera = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "zve10/DSC0001.HIF")
        camera.capturedAt = t0.addingTimeInterval(9 * 60)
        let guess = ItineraryBuilder.placeGuess(for: camera, members: [harbor, offshore, camera], offsets: [:])
        XCTAssertEqual(guess?.relation, .insideStay)
        XCTAssertEqual(guess?.point.latitude ?? 0, 45.39, accuracy: 0.001)
    }

    func testCameraShotNearOnlyOnePhoneShotUsesThatShot() {
        let summit = gpsClip(
            id: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            path: "phone/a.jpg",
            at: t0,
            latitude: 45.43,
            longitude: 141.02
        )
        let ferry = gpsClip(
            id: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
            path: "phone/b.jpg",
            at: t0.addingTimeInterval(4 * 3600),
            latitude: 45.24,
            longitude: 141.68
        )
        var drone = clip(id: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD", relativePath: "flip/DJI_0001.MP4")
        drone.capturedAt = t0.addingTimeInterval(25 * 60)
        let guess = ItineraryBuilder.placeGuess(for: drone, members: [summit, ferry, drone], offsets: [:])
        XCTAssertEqual(guess?.relation, .insideStay)
        XCTAssertEqual(guess?.point.latitude ?? 0, 45.43, accuracy: 0.0001)
        XCTAssertNotNil(ItineraryBuilder.mapCoordinate(for: drone, guess: guess, preview: nil))
    }

    func testLargeTripGuessesEveryClipQuicklyAndMatchesSingleGuess() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var members: [Footage] = []
        for index in 0..<1500 {
            let time = t0.addingTimeInterval(Double(index) * 60)
            if index.isMultiple(of: 2) {
                var item = gpsClip(
                    id: UUID().uuidString,
                    path: "trip/IMG_\(index).heic",
                    at: time,
                    latitude: 35.0 + Double(index / 100) * 0.05,
                    longitude: 139.0 + Double(index / 100) * 0.05
                )
                item.phash = String(repeating: index.isMultiple(of: 4) ? "10" : "01", count: 32)
                members.append(item)
            } else {
                var item = clip(id: UUID().uuidString, relativePath: "trip/VID_\(index).mov")
                item.capturedAtLocal = "2023-11-14 \(String(format: "%02d", (index / 60) % 24)):\(String(format: "%02d", index % 60)):00"
                item.capturedAt = time
                members.append(item)
            }
        }
        let started = Date()
        let context = ItineraryGuessContext(members: members, offsets: [:])
        let guesses = members.filter { !$0.captureMetadata.hasGPS }.map { context.guess(for: $0) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        XCTAssertEqual(guesses.compactMap { $0 }.count, guesses.count)
        let sample = members[1]
        XCTAssertEqual(
            context.guess(for: sample),
            ItineraryBuilder.placeGuess(for: sample, members: members, offsets: [:])
        )
    }

    private func gpsClip(
        id: String,
        path: String,
        at date: Date,
        latitude: Double,
        longitude: Double
    ) -> Footage {
        var item = clip(id: id, relativePath: path)
        item.capturedAt = date
        item.capturedAtHasTimeZone = true
        item.latitude = latitude
        item.longitude = longitude
        item.gpsSource = .header
        return item
    }

    private func clip(
        id: String = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
        relativePath: String = "clip.jpg"
    ) -> Footage {
        Footage(
            id: UUID(uuidString: id)!,
            warehouseID: warehouse,
            relativePath: relativePath,
            filename: (relativePath as NSString).lastPathComponent,
            size: 1,
            mtime: 1,
            contentHash: "h",
            phash: nil,
            status: .available,
            duration: nil,
            width: 10,
            height: 10,
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0),
            parentID: nil,
            userNotes: "",
            tags: [],
            capturedAt: nil
        )
    }
}

final class ItineraryMapCameraTests: XCTestCase {
    func testFitAllPinsPadsTheSpanToShowEveryPoint() {
        let region = ItineraryMapCamera.region(fitting: [
            (25.0, 121.5),
            (25.1, 121.6),
        ])
        XCTAssertEqual(region?.latitude ?? 0, 25.05, accuracy: 0.0001)
        XCTAssertEqual(region?.longitude ?? 0, 121.55, accuracy: 0.0001)
        XCTAssertEqual(region?.latitudeDelta ?? 0, 0.1 * ItineraryMapCamera.padding, accuracy: 0.0001)
        XCTAssertEqual(region?.longitudeDelta ?? 0, 0.1 * ItineraryMapCamera.padding, accuracy: 0.0001)
    }

    func testSinglePinUsesACloseFocus() {
        let region = ItineraryMapCamera.region(fitting: [(35.6, 139.7)])
        XCTAssertEqual(region?.latitudeDelta, ItineraryMapCamera.singleFocusDelta)
        XCTAssertEqual(region?.longitudeDelta, ItineraryMapCamera.singleFocusDelta)
        let focused = ItineraryMapCamera.region(focusing: (35.6, 139.7))
        XCTAssertEqual(focused.latitude, 35.6)
        XCTAssertEqual(focused.longitude, 139.7)
    }

    func testEmptyPointsHaveNoRegion() {
        XCTAssertNil(ItineraryMapCamera.region(fitting: []))
    }

    func testSmallCameraMovesStayInTheSameWindow() {
        let window = ItineraryMapWindow(latitude: 35.67, longitude: 139.70, latitudeDelta: 0.20, longitudeDelta: 0.20)
        let nudged = ItineraryMapWindow(latitude: 35.68, longitude: 139.71, latitudeDelta: 0.21, longitudeDelta: 0.19)
        XCTAssertEqual(ItineraryMapCamera.quantized(window), ItineraryMapCamera.quantized(nudged))
        XCTAssertTrue(window.contains(latitude: 35.67, longitude: 139.70, pad: 0))
        XCTAssertFalse(window.contains(latitude: 43.0, longitude: 141.0, pad: ItineraryMapCamera.windowPad))
    }

    func testFocusLeavesTheMapAloneWhenThePinIsAlreadyShown() {
        let street = ItineraryMapWindow(latitude: 35.67, longitude: 139.70, latitudeDelta: 0.008, longitudeDelta: 0.01)
        XCTAssertNil(ItineraryMapCamera.focusWindow(for: (35.671, 139.701), current: street))
    }

    func testFocusPansWithoutZoomingWhenThePinIsOffScreen() {
        let street = ItineraryMapWindow(latitude: 35.67, longitude: 139.70, latitudeDelta: 0.008, longitudeDelta: 0.01)
        let target = ItineraryMapCamera.focusWindow(for: (35.70, 139.80), current: street)
        XCTAssertEqual(target?.latitude, 35.70)
        XCTAssertEqual(target?.latitudeDelta, 0.008)
        XCTAssertEqual(target?.longitudeDelta, 0.01)
    }

    func testFocusZoomsInWhenThePinIsInsideACount() {
        let trip = ItineraryMapWindow(latitude: 38, longitude: 140, latitudeDelta: 8, longitudeDelta: 12)
        let target = ItineraryMapCamera.focusWindow(for: (35.67, 139.70), current: trip)
        XCTAssertEqual(target?.latitudeDelta, ItineraryMapCamera.focusLatitudeDelta)
        XCTAssertFalse(ItineraryMapCamera.clustersPins(latitudeDelta: target?.latitudeDelta ?? 1))
    }

    func testFarZoomGroupsNearbyPinsAndCloseZoomDoesNot() {
        let points: [(latitude: Double, longitude: Double)] = [
            (35.6697, 139.7039),
            (35.6698, 139.7040),
            (35.70, 139.80),
        ]
        let far = ItineraryMapCamera.clusterGroups(points: points, latitudeDelta: 0.2)
        XCTAssertEqual(far.count, 2)
        XCTAssertEqual(far[0].count, 2)
        let near = ItineraryMapCamera.clusterGroups(points: points, latitudeDelta: 0.00009)
        XCTAssertEqual(near.count, 3)
    }

    func testCloseZoomStopsClustering() {
        XCTAssertTrue(ItineraryMapCamera.clustersPins(latitudeDelta: 1.0))
        XCTAssertTrue(ItineraryMapCamera.clustersPins(latitudeDelta: 0.05))
        XCTAssertFalse(ItineraryMapCamera.clustersPins(latitudeDelta: 0.00009))
        XCTAssertFalse(ItineraryMapCamera.clustersPins(latitudeDelta: 0.002))
    }

    func testStackedPinsSpreadAroundACircle() {
        XCTAssertEqual(ItineraryMapCamera.spreadOffsets(count: 1), [.zero])
        let eight = ItineraryMapCamera.spreadOffsets(count: 8)
        XCTAssertEqual(eight.count, 8)
        XCTAssertGreaterThan(abs(eight[0].x) + abs(eight[0].y), 10)
        XCTAssertEqual(Set(eight.map { "\($0.x.rounded())|\($0.y.rounded())" }).count, 8)
    }

    func testRedrawKeyChangesWhenCrossingTheCountThreshold() {
        // 0.0125 和 0.0115 分階後在同一格，但一個收數字、一個拆開，要重畫。
        let counts = ItineraryMapWindow(latitude: 35.67, longitude: 139.70, latitudeDelta: 0.0125, longitudeDelta: 0.0125)
        let pins = ItineraryMapWindow(latitude: 35.67, longitude: 139.70, latitudeDelta: 0.0115, longitudeDelta: 0.0125)
        XCTAssertEqual(ItineraryMapCamera.quantized(counts).latitudeDelta, ItineraryMapCamera.quantized(pins).latitudeDelta)
        XCTAssertNotEqual(
            ItineraryMapCamera.annotationKey(revision: 1, selectedID: nil, window: counts),
            ItineraryMapCamera.annotationKey(revision: 1, selectedID: nil, window: pins)
        )
        XCTAssertEqual(
            ItineraryMapCamera.annotationKey(revision: 1, selectedID: nil, window: pins),
            ItineraryMapCamera.annotationKey(revision: 1, selectedID: nil, window: pins)
        )
    }

    func testFocusPansOnATallNarrowMapWhenThePinIsPastTheSide() {
        let tall = ItineraryMapWindow(latitude: 35.67, longitude: 139.70, latitudeDelta: 0.008, longitudeDelta: 0.002)
        XCTAssertFalse(tall.contains(latitude: 35.67, longitude: 139.703, pad: 0))
        XCTAssertTrue(tall.contains(latitude: 35.673, longitude: 139.70, pad: 0))
        let target = ItineraryMapCamera.focusWindow(for: (35.67, 139.703), current: tall)
        XCTAssertEqual(target?.longitude, 139.703)
        XCTAssertEqual(target?.longitudeDelta, 0.002)
    }

    func testStackedPinsAcrossACellEdgeStillStack() {
        let cell = ItineraryMapCamera.stackMeters / 111_000
        let edge = ((35.0 / cell).rounded(.down) + 1) * cell
        let groups = ItineraryMapCamera.stackGroups(points: [
            (edge - 0.000001, 139.70),
            (edge + 0.000001, 139.70),
            (edge + 0.001, 139.70),
        ])
        XCTAssertEqual(groups, [[0, 1], [2]])
        // 北緯 60 度經度差 0.0003 約 17 公尺，算一疊；0.0004 約 22 公尺就分開。
        XCTAssertEqual(ItineraryMapCamera.stackGroups(points: [(60.0, 10.0), (60.0, 10.0003)]), [[0, 1]])
        XCTAssertEqual(ItineraryMapCamera.stackGroups(points: [(60.0, 10.0), (60.0, 10.0004)]), [[0], [1]])
    }

    func testCountZoomFitsItsMembersCentredOnThem() {
        // 數字的位置是平均，拉近要以範圍中心為準：三張擠在西邊、一張在東邊。
        let points: [(latitude: Double, longitude: Double)] = [
            (35.60, 139.60), (35.601, 139.601), (35.602, 139.602), (35.70, 139.80),
        ]
        let region = ItineraryMapCamera.countZoomRegion(fitting: points)
        XCTAssertEqual(region?.latitude ?? 0, 35.65, accuracy: 1e-9)
        XCTAssertEqual(region?.longitude ?? 0, 139.70, accuracy: 1e-9)
        XCTAssertEqual(region?.latitudeDelta ?? 0, 0.10 * ItineraryMapCamera.padding, accuracy: 1e-9)
        XCTAssertEqual(region?.longitudeDelta ?? 0, 0.20 * ItineraryMapCamera.padding, accuracy: 1e-9)
        for point in points {
            let window = ItineraryMapWindow(
                latitude: region!.latitude,
                longitude: region!.longitude,
                latitudeDelta: region!.latitudeDelta,
                longitudeDelta: region!.longitudeDelta
            )
            XCTAssertTrue(window.contains(latitude: point.latitude, longitude: point.longitude, pad: 0))
        }
        XCTAssertNil(ItineraryMapCamera.countZoomRegion(fitting: []))
    }

    func testCountAtOneSpotZoomsToStreetSoPinsFanOut() {
        let same: [(latitude: Double, longitude: Double)] = [(35.6698, 139.7035), (35.6698, 139.7035), (35.66981, 139.70351)]
        let region = ItineraryMapCamera.countZoomRegion(fitting: same)
        XCTAssertEqual(region?.latitudeDelta, ItineraryMapCamera.focusLatitudeDelta)
        XCTAssertEqual(region?.longitudeDelta, ItineraryMapCamera.focusLatitudeDelta)
        XCTAssertEqual(region?.latitude ?? 0, 35.669805, accuracy: 1e-9)
        XCTAssertFalse(ItineraryMapCamera.clustersPins(latitudeDelta: region?.latitudeDelta ?? 1))
    }

    func testSelectionSyncOnlySelectsPinsWellInsideTheMap() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        XCTAssertTrue(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: 400, y: 250), in: bounds))
        // 拖走後選到的那張在畫面外：不選，免得地圖被拉回去。
        XCTAssertFalse(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: -300, y: 250), in: bounds))
        XCTAssertFalse(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: 400, y: 900), in: bounds))
        // 貼著邊，開氣泡也會捲動：先不選。
        XCTAssertFalse(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: 795, y: 250), in: bounds))
        XCTAssertFalse(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: 400, y: 10), in: bounds))
        XCTAssertTrue(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: 60, y: 60), in: bounds))
        XCTAssertFalse(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: CGFloat.nan, y: 60), in: bounds))
        XCTAssertFalse(ItineraryMapCamera.canSelectWithoutScrolling(pinAt: CGPoint(x: 10, y: 10), in: .zero))
        // 很小的地圖邊界跟著縮，正中間仍選得到。
        XCTAssertTrue(ItineraryMapCamera.canSelectWithoutScrolling(
            pinAt: CGPoint(x: 60, y: 40),
            in: CGRect(x: 0, y: 0, width: 120, height: 80)
        ))
    }

    func testDoubleClickOnMapPicksPinCountOrMapZoom() {
        let id = UUID()
        XCTAssertEqual(ItineraryMapDoubleClick.resolve(hit: .pin(id), insideCountZoom: false), .revealPin(id))
        XCTAssertEqual(ItineraryMapDoubleClick.resolve(hit: .count, insideCountZoom: false), .zoomCount)
        XCTAssertEqual(ItineraryMapDoubleClick.resolve(hit: .empty, insideCountZoom: false), .mapZoom)
        // 點數字後拉近中的第二下：拆開後游標下剛好有一張，也不算雙擊那一張。
        XCTAssertEqual(ItineraryMapDoubleClick.resolve(hit: .pin(id), insideCountZoom: true), .continueCountZoom)
        XCTAssertEqual(ItineraryMapDoubleClick.resolve(hit: .empty, insideCountZoom: true), .continueCountZoom)
        XCTAssertTrue(ItineraryMapDoubleClick.revealPin(id).handledByUs)
        XCTAssertTrue(ItineraryMapDoubleClick.zoomCount.handledByUs)
        XCTAssertTrue(ItineraryMapDoubleClick.continueCountZoom.handledByUs)
        XCTAssertFalse(ItineraryMapDoubleClick.mapZoom.handledByUs, "empty map keeps MapKit zoom")
    }

    func testRevealInGridOnlyWhenTheItemIsInTheResults() {
        let shown = UUID()
        let hidden = UUID()
        XCTAssertEqual(GridRevealPolicy.decide(id: shown, visibleIDs: [UUID(), shown]), .reveal)
        XCTAssertEqual(GridRevealPolicy.decide(id: hidden, visibleIDs: [shown]), .hiddenByFilter)
        XCTAssertEqual(GridRevealPolicy.decide(id: hidden, visibleIDs: []), .hiddenByFilter)
        XCTAssertNotEqual(GridRevealRequest(footageID: shown), GridRevealRequest(footageID: shown), "each double-click is a new request")
    }

    func testRejectsWorldSizedSavedCameraWhenContentIsLocal() {
        let saved = FittedMapRegion(latitude: 0, longitude: 0, latitudeDelta: 80, longitudeDelta: 160)
        let fit = FittedMapRegion(latitude: 35.6, longitude: 139.7, latitudeDelta: 0.04, longitudeDelta: 0.04)
        XCTAssertFalse(saved.isPlausible(forContent: fit))
        XCTAssertTrue(fit.isUsable)
    }
}

final class ItineraryRouteTests: XCTestCase {
    func testLandHopUsesStraightDashedSegment() {
        let taipei = (latitude: 25.033, longitude: 121.565)
        let kaohsiung = (latitude: 22.627, longitude: 120.301)
        XCTAssertEqual(ItineraryRoute.kind(from: taipei, to: kaohsiung), .land)
        let segments = ItineraryRoute.segments(connecting: [taipei, kaohsiung])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].kind, .land)
        XCTAssertEqual(segments[0].points.count, 2)
    }

    func testSeaHopUsesGeodesicArc() {
        let taipei = (latitude: 25.033, longitude: 121.565)
        let brisbane = (latitude: -27.470, longitude: 153.026)
        XCTAssertEqual(ItineraryRoute.kind(from: taipei, to: brisbane), .sea)
        let segments = ItineraryRoute.segments(connecting: [taipei, brisbane])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].kind, .sea)
        XCTAssertGreaterThan(segments[0].points.count, 2)
        let mid = segments[0].points[segments[0].points.count / 2]
        XCTAssertLessThan(mid.latitude, taipei.latitude)
        XCTAssertGreaterThan(mid.latitude, brisbane.latitude)
    }

    func testNearbyOceanPointsStayStraight() {
        let a = (latitude: 0.0, longitude: 0.0)
        let b = (latitude: 0.01, longitude: 0.01)
        XCTAssertEqual(ItineraryRoute.kind(from: a, to: b), .land)
    }

    func testBrisbaneSuburbsStayOnLand() {
        let northgate = (latitude: -27.391, longitude: 153.068)
        let clayfield = (latitude: -27.418, longitude: 153.057)
        XCTAssertEqual(ItineraryRoute.kind(from: northgate, to: clayfield), .land)
    }

    func testIgnoresExaggeratedJumpInABurst() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let tokyo = ItineraryRoute.TimedPoint(latitude: 35.62, longitude: 139.78, time: t0)
        let newYork = ItineraryRoute.TimedPoint(latitude: 40.64, longitude: -73.78, time: t0.addingTimeInterval(2))
        XCTAssertFalse(ItineraryRoute.isPlausibleHop(from: tokyo, to: newYork))
        XCTAssertTrue(ItineraryRoute.segments(connecting: [tokyo, newYork]).isEmpty)
    }

    func testDropsASpikeAndReconnectsNearbyShots() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = ItineraryRoute.TimedPoint(latitude: 35.620, longitude: 139.780, time: t0)
        let spike = ItineraryRoute.TimedPoint(latitude: 1.35, longitude: 103.82, time: t0.addingTimeInterval(1))
        let next = ItineraryRoute.TimedPoint(latitude: 35.621, longitude: 139.781, time: t0.addingTimeInterval(8))
        let segments = ItineraryRoute.segments(connecting: [first, spike, next])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].kind, .land)
        XCTAssertEqual(segments[0].points.count, 2)
        XCTAssertEqual(segments[0].points[0].latitude, 35.620, accuracy: 0.0001)
        XCTAssertEqual(segments[0].points[1].latitude, 35.621, accuracy: 0.0001)
    }

    func testKeepsARealFlightSpreadOverHours() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let tokyo = ItineraryRoute.TimedPoint(latitude: 35.62, longitude: 139.78, time: t0)
        let taipei = ItineraryRoute.TimedPoint(latitude: 25.08, longitude: 121.23, time: t0.addingTimeInterval(3 * 60 * 60))
        XCTAssertTrue(ItineraryRoute.isPlausibleHop(from: tokyo, to: taipei))
        XCTAssertFalse(ItineraryRoute.segments(connecting: [tokyo, taipei]).isEmpty)
    }

    func testFitIgnoresTheSpike() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let points = [
            ItineraryRoute.TimedPoint(latitude: 35.62, longitude: 139.78, time: t0),
            ItineraryRoute.TimedPoint(latitude: 0, longitude: 0, time: t0.addingTimeInterval(1)),
            ItineraryRoute.TimedPoint(latitude: 35.63, longitude: 139.79, time: t0.addingTimeInterval(12)),
        ]
        let fit = ItineraryRoute.coordinatesForFit(from: points)
        XCTAssertEqual(fit.count, 2)
        XCTAssertTrue(fit.allSatisfy { $0.latitude > 30 })
    }
}

final class ItineraryMapRegionStoreTests: XCTestCase {
    func testSavedMapRegionRoundTripsInJSON() throws {
        var record = ItineraryRecord(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            name: "布里斯本",
            source: .timeline,
            gpxFilename: nil,
            folder: "",
            memberIDs: [],
            pendingIDs: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        record.savedMapRegion = FittedMapRegion(
            latitude: -27.4,
            longitude: 153.05,
            latitudeDelta: 0.12,
            longitudeDelta: 0.18
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode([record])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode([ItineraryRecord].self, from: data)
        XCTAssertEqual(loaded[0].savedMapRegion?.latitude ?? 0, -27.4, accuracy: 0.0001)
        XCTAssertEqual(loaded[0].savedMapRegion?.longitude ?? 0, 153.05, accuracy: 0.0001)
        XCTAssertEqual(loaded[0].savedMapRegion?.latitudeDelta ?? 0, 0.12, accuracy: 0.0001)
        XCTAssertEqual(loaded[0].savedMapRegion?.longitudeDelta ?? 0, 0.18, accuracy: 0.0001)
    }

    func testLegacyItineraryJSONHasNoSavedCamera() throws {
        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"東京","source":"timeline","folder":"","memberIDs":[],"pendingIDs":[],"createdAt":"2023-11-14T22:13:20Z"}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode([ItineraryRecord].self, from: Data(json.utf8))
        XCTAssertNil(loaded[0].savedMapRegion)
        XCTAssertEqual(loaded[0].name, "東京")
    }
}
