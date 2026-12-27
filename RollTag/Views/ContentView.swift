import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.locale) private var locale
    @Environment(\.rollTagFonts) private var fonts

    var body: some View {
        ZStack {
            NavigationSplitView {
                SidebarView(model: model)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            } detail: {
                rightColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .navigationSplitViewColumnWidth(min: 640, ideal: 960)
            }
            .navigationSplitViewStyle(.prominentDetail)
            .navigationTitle(title)
            .toolbar(model.playback.isFullscreen && (!model.isDualScreen || model.dualScreenItineraryMapOnPrimary) ? .hidden : .automatic)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.showHelp = true
                    } label: {
                        Label(String(localized: "help.title"), systemImage: "book")
                    }
                    .help(String(localized: "help.open"))
                }
            }

            if !model.isDualScreen || model.dualScreenItineraryMapOnPrimary {
                FullscreenOverlay(model: model)
            }
        }
        .background(WindowIDMarker(id: AppModel.libraryWindowID))
        .onDrop(of: [.fileURL], isTargeted: nil, perform: handleDrop)
        .onChange(of: model.showDuplicates) { _, shouldOpen in
            if shouldOpen {
                openWindow(id: "duplicates")
                model.showDuplicates = false
            }
        }
        .onChange(of: model.showShortcuts) { _, shouldOpen in
            if shouldOpen {
                openWindow(id: "shortcuts")
                model.showShortcuts = false
            }
        }
        .onChange(of: model.showHelp) { _, shouldOpen in
            if shouldOpen {
                openWindow(id: "help")
                model.showHelp = false
            }
        }
        .onChange(of: model.openPlayerStage) { _, shouldOpen in
            if shouldOpen {
                openWindow(id: AppModel.playerStageWindowID)
            } else {
                dismissWindow(id: AppModel.playerStageWindowID)
            }
        }
        .onChange(of: model.trimSession) { _, session in
            if session != nil {
                openWindow(id: "trim")
            } else {
                dismissWindow(id: "trim")
            }
        }
        .overlay(alignment: .bottom) {
            ScanStatusOverlay(model: model)
        }
        .confirmationDialog(
            String(
                format: String(localized: "missing.deleteCountConfirm"),
                locale: .current,
                model.missingDeleteDialogCount
            ),
            isPresented: Binding(
                get: { model.pendingMissingDeleteIDs != nil },
                set: { if !$0 { model.cancelMissingDelete() } }
            ),
            titleVisibility: .visible
        ) {
            Button(String(localized: "missing.deleteConfirmAction"), role: .destructive) {
                model.confirmDeleteMissing()
            }
            Button(String(localized: "duplicates.cancel"), role: .cancel) {
                model.cancelMissingDelete()
            }
        } message: {
            Text(String(localized: "missing.deleteRecordsOnly"))
        }
        .confirmationDialog(
            model.pendingItineraryDelete.map(model.itineraryDeleteTitle) ?? "",
            isPresented: Binding(
                get: { model.pendingItineraryDelete != nil },
                set: { if !$0 { model.cancelPendingItineraryDelete() } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingItineraryDelete
        ) { _ in
            Button(String(localized: "itinerary.delete.confirmAction"), role: .destructive) {
                model.confirmPendingItineraryDelete()
            }
            Button(String(localized: "itinerary.delete.cancel"), role: .cancel) {
                model.cancelPendingItineraryDelete()
            }
        } message: { _ in
            Text(String(localized: "itinerary.delete.confirmMessage"))
        }
        .sheet(item: $model.missingLocalModelPrompt) { prompt in
            MissingLocalModelSheet(model: model, prompt: prompt)
        }
        .sheet(item: $model.clipPlan) { plan in
            ClipTaggingPlanSheet(model: model, plan: plan)
        }
        .sheet(item: $model.clipSummary) { summary in
            ClipTaggingSummarySheet(model: model, summary: summary)
        }
        .confirmationDialog(
            String(localized: "clip.undo.title"),
            isPresented: Binding(
                get: { model.pendingBatchUndo != nil },
                set: { if !$0 { model.pendingBatchUndo = nil } }
            ),
            presenting: model.pendingBatchUndo
        ) { batch in
            Button(String(localized: "clip.undo.confirm"), role: .destructive) {
                model.undoAIBatch(batch)
            }
            Button(String(localized: "clip.cancel"), role: .cancel) {}
        } message: { batch in
            Text(String(
                format: String(localized: "clip.undo.message"), locale: .current,
                LocalAIScheme.title(forModel: batch.model),
                batch.createdAt.formatted(date: .abbreviated, time: .shortened),
                batch.itemCount
            ))
        }
        .sheet(item: $model.folderTimeOffsetPrompt) { prompt in
            FolderTimeOffsetSheet(model: model, prompt: prompt)
        }
        .alert(
            String(localized: "itinerary.rename.title"),
            isPresented: Binding(
                get: { model.itineraryRenamePrompt != nil },
                set: { if !$0 { model.itineraryRenamePrompt = nil } }
            )
        ) {
            TextField(String(localized: "itinerary.rename.placeholder"), text: $model.itineraryRenameDraft)
            Button(String(localized: "itinerary.rename.save")) {
                model.confirmRenameItinerary()
            }
            .keyboardShortcut(.defaultAction)
            Button(String(localized: "itinerary.rename.cancel"), role: .cancel) {
                model.itineraryRenamePrompt = nil
            }
        }
    }

    private var rightColumn: some View {
        VStack(spacing: 0) {
            if model.sidebarSelection == .collection(.duplicates) {
                DuplicatesWorkspace(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.sidebarSelection == .collection(.retouch) {
                RetouchReviewWorkspace(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    libraryBar
                    if model.isDualScreen {
                        VStack(spacing: 0) {
                            WorkScopeBanner(model: model)
                            if model.isShowingItineraryMap {
                                VSplitView {
                                    ItineraryOrPlayerView(
                                        model: model,
                                        showsMap: ItineraryPlayerPlacement.libraryShowsMap(
                                            isItinerary: true,
                                            isDualScreen: true,
                                            mapOnPrimary: model.dualScreenItineraryMapOnPrimary
                                        )
                                    )
                                    .frame(minHeight: 220)
                                    FootageGridView(model: model)
                                        .frame(minHeight: 160)
                                }
                            } else {
                                FootageGridView(model: model)
                                    .frame(maxWidth: .infinity, minHeight: 160)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VSplitView {
                            HSplitView {
                                playbackStage
                                    .frame(minWidth: 280, minHeight: 180)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                InspectorView(model: model)
                                    .frame(minWidth: 220, idealWidth: 300, maxWidth: 560)
                                    .frame(maxHeight: .infinity)
                            }
                            .frame(maxWidth: .infinity, minHeight: 220)

                            VStack(spacing: 0) {
                                WorkScopeBanner(model: model)
                                FootageGridView(model: model)
                                    .frame(maxWidth: .infinity, minHeight: 160)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                ScanToolbarItem(model: model)
            }
        }
    }

    private var libraryBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(fonts.headline)
                    .foregroundStyle(.secondary)
                TextField(searchPrompt, text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(fonts.body)
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
            }

            Menu {
                ForEach(LibrarySort.allCases) { option in
                    Button {
                        model.selectLibrarySort(option)
                    } label: {
                        if model.librarySort == option {
                            Label(
                                String(localized: String.LocalizationValue(option.localizationKey)),
                                systemImage: "checkmark"
                            )
                        } else {
                            Text(String(localized: String.LocalizationValue(option.localizationKey)))
                        }
                    }
                }
                Divider()
                Button {
                    model.sortAscending = true
                } label: {
                    if model.sortAscending {
                        Label(String(localized: "sort.ascending"), systemImage: "checkmark")
                    } else {
                        Text(String(localized: "sort.ascending"))
                    }
                }
                Button {
                    model.sortAscending = false
                } label: {
                    if !model.sortAscending {
                        Label(String(localized: "sort.descending"), systemImage: "checkmark")
                    } else {
                        Text(String(localized: "sort.descending"))
                    }
                }
            } label: {
                Label(
                    String(localized: String.LocalizationValue(model.librarySort.localizationKey)),
                    systemImage: "arrow.up.arrow.down"
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
            }
            .help(String(localized: "sort.title"))
            if model.sidebarSelection == .collection(.missing), !model.visibleMissingIDs.isEmpty {
                Button(String(localized: "missing.deleteAll"), role: .destructive) {
                    model.proposeDeleteAllVisibleMissing()
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var title: String {
        let base: String = {
            switch model.sidebarSelection {
            case .collection(let collection):
                String(localized: String.LocalizationValue(collection.localizationKey))
            case .warehouse(let id):
                model.warehouses.first(where: { $0.id == id })?.preference.name ?? String(localized: "app.name")
            case .warehouseFolder(let id, let path):
                folderTitle(warehouseID: id, path: path)
            case .gpx(let id, let filename):
                model.gpxDisplayName(warehouseID: id, filename: filename)
            case .itinerary(let id, let itineraryID):
                model.itineraryDisplayName(warehouseID: id, itineraryID: itineraryID)
            case .tagCategory(let id):
                model.populatedTagCategories.first(where: { $0.id == id })?.title
                    ?? model.catalog.categories.first(where: { $0.id == id })?.localizedName(locale: TagCatalogLoader.localeID(from: locale))
                    ?? String(localized: "tags.customCategory")
            }
        }()
        if model.workFolders.count > 1 {
            return String(localized: "scope.title \(base) \(model.workFolderSummary)")
        }
        return base
    }

    @ViewBuilder
    private var playbackStage: some View {
        if model.isShowingItineraryMap {
            ItineraryMapView(model: model)
                .id(model.currentItinerary?.id)
        } else {
            PlayerPaneView(model: model)
        }
    }

    private var searchPrompt: String {
        if model.workFolders.count > 1 {
            return String(localized: "search.promptInFolders \(model.workFolderSummary)")
        }
        if case .warehouseFolder(_, let path) = model.sidebarSelection {
            let folder = (path as NSString).lastPathComponent
            return String(localized: "search.promptInFolder \(folder)")
        }
        if let only = model.workFolders.first {
            return String(localized: "search.promptInFolder \(only.folderName)")
        }
        return String(localized: "search.prompt")
    }

    private func folderTitle(warehouseID: UUID, path: String) -> String {
        let folder = (path as NSString).lastPathComponent
        if let name = model.warehouses.first(where: { $0.id == warehouseID })?.preference.name {
            return "\(name) / \(path)"
        }
        return folder
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
                Task { @MainActor in
                    model.addWarehouse(url: url)
                }
            }
        }
        return true
    }
}

private struct FullscreenOverlay: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.playback.isFullscreen {
            FullscreenPlayerView(model: model)
                .ignoresSafeArea()
                .zIndex(20)
        }
    }
}

private struct ScanStatusOverlay: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.playback.isFullscreen && (!model.isDualScreen || model.dualScreenItineraryMapOnPrimary) {
            EmptyView()
        } else if let progress = model.scanProgress {
            ScanProgressBanner(progress: progress, model: model)
        } else if !model.statusMessage.isEmpty {
            Text(AITaggingProgressCopy.attributedLine(model.statusMessage))
                .font(.caption)
                .multilineTextAlignment(.leading)
                .lineLimit(4)
                .tint(.accentColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 480, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(12)
        }
    }
}

private struct ScanToolbarItem: View {
    @Bindable var model: AppModel

    var body: some View {
        if let progress = model.scanProgress {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                if progress.showsPercent {
                    Text("\(progress.percentInt)%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } else if model.warehouses.contains(where: \.isReconciling) || model.isBusy {
            ProgressView()
                .controlSize(.small)
        }
    }
}

private struct MissingLocalModelSheet: View {
    @Bindable var model: AppModel
    let prompt: MissingLocalModelPrompt

    /// The disk can be connected or unplugged while the sheet is open, so these follow the live state.
    private var missingDisk: String? { model.localAIModels.location.missingDisk }
    private var isInstalled: Bool { model.localAIModels.isInstalled(prompt.scheme) }

    private var title: String {
        if let missingDisk {
            return String(format: String(localized: "ai.missingModel.disk.title"), locale: .current, missingDisk)
        }
        return String(
            format: String(localized: isInstalled ? "ai.missingModel.ready.title" : "ai.missingModel.title"),
            prompt.scheme.title
        )
    }

    private var message: String {
        if let missingDisk {
            return String(
                format: String(localized: "ai.missingModel.disk.message"), locale: .current, prompt.scheme.title, missingDisk
            )
        }
        if isInstalled { return String(localized: "ai.missingModel.ready.message") }
        return String(
            format: String(localized: "ai.missingModel.message"),
            prompt.scheme.title,
            LocalAIStore.modelSizeString(for: prompt.scheme)
        )
    }

    private var icon: String {
        if missingDisk != nil { return "externaldrive.badge.xmark" }
        return isInstalled ? "checkmark.circle.fill" : "arrow.down.circle.fill"
    }

    var body: some View {
        VStack(spacing: 20) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 38))
                    .foregroundStyle(missingDisk != nil ? Color.orange : Color.accentColor)

                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.headline)

                    Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if model.isLocalAIModelDownloading(prompt.scheme) {
                VStack(alignment: .leading, spacing: 10) {
                    let progress = model.localAIDownloadProgress[prompt.scheme] ?? 0
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                    HStack {
                        Text(String(format: String(localized: "ai.missingModel.downloadingNotice"), Int(progress * 100)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(String(localized: "settings.ai.local.cancelButton")) {
                            model.cancelLocalAIDownload(prompt.scheme)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(14)
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            } else {
                VStack(spacing: 10) {
                    if missingDisk != nil || isInstalled {
                        Button {
                            model.retryMissingModelPrompt()
                        } label: {
                            HStack {
                                Image(systemName: "sparkles")
                                Text(String(localized: "ai.missingModel.tagNow"))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(missingDisk != nil)
                    } else {
                        Button {
                            model.downloadAndTagWithMissingModel()
                        } label: {
                            HStack {
                                Image(systemName: "arrow.down.circle")
                                Text(String(format: String(localized: "ai.missingModel.downloadAndTag"), LocalAIStore.modelSizeString(for: prompt.scheme)))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }

                    Button {
                        model.useAppleVisionForMissingModel()
                    } label: {
                        HStack {
                            Image(systemName: "sparkles")
                            Text(String(localized: "ai.missingModel.useAppleVision"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    if !model.preference.ai.cloudTaggingRoutes().isEmpty {
                        Button {
                            model.useCloudFallbackForMissingModel()
                        } label: {
                            HStack {
                                Image(systemName: "cloud")
                                Text(String(localized: "ai.missingModel.useCloud"))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }

                    Button(String(localized: "duplicates.cancel")) {
                        model.cancelMissingModelPrompt()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}
