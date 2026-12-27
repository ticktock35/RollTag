import CoreGraphics
import Foundation

/// What a run will do, shown before it starts.
struct ClipTaggingPlan: Identifiable, Equatable {
    struct Clip: Equatable {
        var id: UUID
        var isVideo: Bool
        /// Already described by 4B or 2B.
        var isDone: Bool
    }

    let id = UUID()
    var scheme: LocalAIScheme
    var clips: [Clip]
    var speed: ClipSpeed

    var doneCount: Int { clips.filter(\.isDone).count }

    func clips(retag: Bool) -> [Clip] { retag ? clips : clips.filter { !$0.isDone } }

    /// Seconds, from this Mac's recent speed with this model. Nil when it has not been measured yet.
    func estimate(retag: Bool) -> Double? {
        let todo = clips(retag: retag)
        let videos = todo.filter(\.isVideo).count
        return speed.estimate(photos: todo.count - videos, videos: videos)
    }
}

struct ClipTaggingRun: Equatable {
    var scheme: LocalAIScheme
    var remaining: [ClipTaggingPlan.Clip]
    var speed: ClipSpeed
    var isPaused = false

    var secondsLeft: Double? {
        let videos = remaining.filter(\.isVideo).count
        return speed.estimate(photos: remaining.count - videos, videos: videos)
    }
}

struct ClipTaggingSummary: Identifiable, Equatable {
    struct Failure: Equatable, Hashable {
        var filename: String
        var reason: String
    }

    let id = UUID()
    var batch: AIBatch
    var done: Int
    var failures: [Failure]
    var left: Int
    /// Why the run ended early, when it was not the user who stopped it.
    var problem: String?
}

enum ClipTaggingCopy {
    /// 「約 1 小時 20 分鐘」. Rounded up to a minute: seconds would promise more than is known.
    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.allowedUnits = [.hour, .minute]
        let minutes = max(1, (seconds / 60).rounded(.up))
        return String(
            format: String(localized: "clip.duration.about"), locale: .current,
            formatter.string(from: minutes * 60) ?? "\(Int(minutes)) min"
        )
    }
}

extension AppModel {
    /// Whether a folder can be handed to the local model from its menu.
    var canPlanClipTagging: Bool {
        preference.ai.localAIEnabled && preference.ai.localAIScheme.isQwen && canStartSilentAI
    }

    func tagFolderWithAI(warehouseID: UUID, folder: String) {
        let ids = FootageFilter.aiTaggableIDs(
            warehouses: warehouses,
            selection: folder.isEmpty ? .warehouse(warehouseID) : .warehouseFolder(warehouseID, folder),
            folderScopes: []
        )
        guard !ids.isEmpty else {
            showTemporaryStatus(String(localized: "clip.folder.empty"))
            return
        }
        Task { await tagWithAI(ids: ids, requireConfirmation: false) }
    }

    func planClipTagging(ids: [UUID], scheme: LocalAIScheme) {
        let wanted = Set(ids)
        let clips = warehouses.filter(\.isOnline).flatMap(\.footage).filter { wanted.contains($0.id) && $0.canAITag }
        guard !clips.isEmpty else {
            showTemporaryStatus(String(localized: "ai.skipped"))
            return
        }
        clipPlan = ClipTaggingPlan(
            scheme: scheme,
            clips: clips.map {
                .init(id: $0.id, isVideo: $0.mediaKind == .video, isDone: $0.aiDescription?.isCurrent == true)
            },
            speed: preference.ai.clipSpeed(of: scheme.defaultModel) ?? ClipSpeed()
        )
    }

    func startClipTagging(retag: Bool) {
        guard let plan = clipPlan else { return }
        clipPlan = nil
        Task { await runClipTagging(plan, retag: retag) }
    }

    /// The clip under way is finished first.
    func toggleClipPause() {
        clipRun?.isPaused.toggle()
    }

    func runClipTagging(_ plan: ClipTaggingPlan, retag: Bool) async {
        let clips = plan.clips(retag: retag)
        guard !clips.isEmpty, !isBusy, !pendingAIConfirmation, activeModelsMove == nil else { return }
        let modelStore = localAIStore
        guard let spec = LocalAIStore.spec(for: plan.scheme) else { return }
        do {
            try modelStore.requireInstalled(plan.scheme, notReady: String(localized: "clip.error.notInstalled"))
        } catch {
            refreshLocalAIModels()
            showTemporaryStatus(error.localizedDescription)
            return
        }
        let folder = modelStore.folder(for: spec)

        isBusy = true
        aiStopRequested = false
        aiTaggingFootageIDs = Set(clips.map(\.id))
        clipRun = ClipTaggingRun(scheme: plan.scheme, remaining: clips, speed: plan.speed)
        let batch = AIBatch(model: plan.scheme.defaultModel)
        let blocked = AITagSuggester.blockedCustomKeys(
            customValues: warehouseCustomTags.map(\.value), glossary: preference.glossary
        )
        var done = 0
        var failures: [ClipTaggingSummary.Failure] = []
        var problem: String?
        var lastResult = ""
        var brokenInARow = 0

        /// Says why a warehouse cannot be used. Returns whether that ends the run: a disk that was taken out does not,
        /// a folder that was moved or deleted does.
        func noteUnavailable(_ warehouseID: UUID) -> Bool {
            guard let db = databases[warehouseID], db.hasMoved,
                  modelStore.volumes.missingDisk(for: db.rootURL.path) == nil
            else {
                problem = String(localized: "clip.problem.offline")
                return false
            }
            problem = String(format: String(localized: "clip.problem.missing"), locale: .current, db.rootURL.path)
            return true
        }

        for (index, clip) in clips.enumerated() {
            // The first clip also waits for the model to load, and so does the first one after a pause.
            let isWarm = await !waitWhilePaused() && index > 0
            if shouldStopAITagging { break }
            defer { clipRun?.remaining.removeFirst() }
            guard let footage = footage(id: clip.id) else { continue }
            publishAIProgress(
                footage: footage, index: index, total: clips.count, provider: plan.scheme.provider, lastResult: lastResult
            )
            guard let warehouse = warehouses.first(where: { $0.id == footage.warehouseID }), warehouse.isOnline,
                  let db = databases[footage.warehouseID], !db.hasMoved
            else {
                // It went away. Not a failure: the next run takes it up again.
                if noteUnavailable(footage.warehouseID) { break }
                continue
            }
            let started = Date()
            do {
                let url = footage.absoluteURL(warehouseRoot: warehouse.preference.url)
                let images = await FrameExtractor.clipImages(url: url)
                if shouldStopAITagging { break }
                guard !images.isEmpty else { throw AITagError.missingFrames }
                let answer = clipAnswer
                let task = Task.detached { try await ClipDescriber.describe(images, model: folder, answer: answer) }
                clipTask = task
                let result = try await task.value
                clipTask = nil
                if shouldStopAITagging { break }

                let live = await MediaMetadata.read(
                    url: url, skipImplausibleHeader: preference.ai.skipImplausibleCaptureDates
                )
                let place = await resolvedPlace(stored: footage.captureMetadata, live: live)
                if shouldStopAITagging { break }
                // The tags may have been edited while the model was working.
                let current = self.footage(id: clip.id) ?? footage
                let folders = pathTags(for: current, in: warehouse, blockedCustomKeys: blocked)
                let located = expandTags(
                    PathTagMatcher.geocodeAssignments(place, catalog: catalog), includeEnglishKeywords: true
                )
                let fromPath = AITagSuggester.finalize(
                    expandTags(folders.tags, includeEnglishKeywords: true), blockedCustomKeys: blocked, vision: nil
                )
                try db.applyAIResult(
                    located + fromPath + result.assignments(catalog: catalog),
                    removing: folders.stale,
                    description: AIDescription(
                        zh: result.captionZH, en: result.captionEN, model: batch.model,
                        promptVersion: ClipPrompt.version, createdAt: Date()
                    ),
                    to: clip.id,
                    batch: batch
                )
                showAIResult(for: clip.id)
                done += 1
                brokenInARow = 0
                lastResult = AITaggingProgressCopy.succeeded(footage.filename, provider: plan.scheme.provider)
                if isWarm { clipRun?.speed.add(seconds: Date().timeIntervalSince(started), isVideo: clip.isVideo) }
            } catch {
                clipTask = nil
                if AITaggingStop.isCancellation(error) || shouldStopAITagging { break }
                if db.hasMoved {
                    if noteUnavailable(footage.warehouseID) { break }
                    continue
                }
                failures.append(.init(filename: footage.filename, reason: error.localizedDescription))
                lastResult = AITaggingProgressCopy.failed(footage.filename, provider: plan.scheme.provider)
                if let disk = modelStore.location().missingDisk {
                    problem = LocalModelsError.diskMissing(disk).localizedDescription
                    break
                }
                // An answer nobody can read is about that clip. Anything else soon proves to be about the model.
                if !(error is ClipDescriber.Failure), !(error is AITagError) {
                    brokenInARow += 1
                    if brokenInARow == 3 {
                        problem = error.localizedDescription
                        break
                    }
                }
            }
        }

        await QwenVisionEngine.shared.unload()
        if let speed = clipRun?.speed, speed != plan.speed {
            preference.ai.setClipSpeed(speed, of: batch.model)
            persistPreference()
        }
        clipRun = nil
        isBusy = false
        aiStopRequested = false
        aiTaggingFootageIDs = []
        if scanProgress?.phase == .tagging { scanProgress = nil }
        reloadFootage()
        refreshLocalAIModels()
        finishClipTagging(ClipTaggingSummary(
            batch: batch, done: done, failures: failures, left: clips.count - done - failures.count, problem: problem
        ))
    }

    /// One clip only needs a line; more get a summary with 「復原這一批」.
    private func finishClipTagging(_ summary: ClipTaggingSummary) {
        if summary.done + summary.failures.count + summary.left > 1 {
            clipSummary = summary
        } else if let failure = summary.failures.first {
            showTemporaryStatus(summary.problem ?? failure.reason)
        } else if summary.done == 1 {
            showTemporaryStatus(String(localized: "ai.doneOne"))
        } else {
            showTemporaryStatus(summary.problem ?? String(localized: "ai.cancelled"))
        }
    }

    /// Whether there was a pause.
    private func waitWhilePaused() async -> Bool {
        guard clipRun?.isPaused == true, !shouldStopAITagging else { return false }
        // Gigabytes nobody uses meanwhile. Going on loads the model again.
        await QwenVisionEngine.shared.unload()
        while clipRun?.isPaused == true, !shouldStopAITagging {
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    // MARK: - 復原這一批

    var canUndoAIBatch: Bool { latestAIBatch != nil && !isBusy && !pendingAIConfirmation }

    func requestUndoAIBatch() {
        guard canUndoAIBatch else { return }
        pendingBatchUndo = latestAIBatch
    }

    func undoAIBatch(_ batch: AIBatch) {
        pendingBatchUndo = nil
        guard !isBusy else { return }
        var count = 0
        var failed: Error?
        for warehouse in warehouses where warehouse.isOnline {
            do {
                count += try databases[warehouse.id]?.undoAIBatch(batch.id) ?? 0
            } catch {
                failed = error
            }
        }
        reloadFootage()
        showTemporaryStatus(
            failed?.localizedDescription
                ?? String(format: String(localized: "clip.undo.done"), locale: .current, count)
        )
    }
}
