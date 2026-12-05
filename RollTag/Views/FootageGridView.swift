import AppKit
import SwiftUI

struct FootageGridView: View {
    @Bindable var model: AppModel
    @FocusState private var gridFocused: Bool

    private let columns = [
        GridItem(.adaptive(minimum: GridNavigation.cellMinimum), spacing: GridNavigation.spacing)
    ]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.visibleResults.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, minHeight: 360)
                } else {
                    LazyVGrid(columns: columns, spacing: GridNavigation.rowSpacing) {
                        ForEach(model.visibleResults) { item in
                            FootageCell(
                                item: item,
                                isSelected: model.selectedIDs.contains(item.id),
                                isMainPlayerItem: model.focusedFootage?.id == item.id && item.footage.mediaKind == .video,
                                warehouseRoot: model.warehouses.first(where: { $0.id == item.footage.warehouseID && $0.isOnline })?.preference.url,
                                thumbRefreshToken: model.thumbRefreshToken,
                                onThumbnail: { image in
                                    guard item.footage.mediaKind == .image else { return }
                                    if let existing = item.footage.phash, !existing.isEmpty { return }
                                    let hash = ThumbnailService.perceptualHash(image)
                                    model.rememberPhash(
                                        id: item.id,
                                        warehouseID: item.footage.warehouseID,
                                        hash: hash
                                    )
                                }
                            )
                            .id(item.id)
                            .background {
                                GeometryReader { geo in
                                    let origin = geo.frame(in: .named("footageGrid")).origin
                                    Color.clear.preference(
                                        key: FootageGridOriginsKey.self,
                                        value: [origin]
                                    )
                                }
                            }
                            .onTapGesture {
                                focusGrid()
                                model.selectSingle(item.id, modifiers: NSEvent.modifierFlags)
                            }
                            .contextMenu {
                                gridContextMenu(for: item)
                            }
                            .mediaFileDrag(enabled: item.footage.status == .available && item.isOnline) {
                                model.fileURLsForDrag(startingAt: item.id)
                            }
                        }
                    }
                    .coordinateSpace(name: "footageGrid")
                    .padding(.horizontal, GridNavigation.horizontalPadding)
                    .padding(.vertical, 10)
                    .onPreferenceChange(FootageGridOriginsKey.self) { origins in
                        DispatchQueue.main.async {
                            model.updateGridColumnCount(fromCellOrigins: origins)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded { focusGrid() }
            )
            .focusable()
            .focused($gridFocused)
            .focusEffectDisabled()
            .onChange(of: gridFocused) { _, focused in
                if focused {
                    model.libraryGridFocused = true
                }
            }
            .onAppear {
                if model.libraryGridFocused || model.focusedFootageID != nil {
                    focusGrid()
                }
            }
            .onChange(of: model.focusedFootageID) { _, id in
                guard let id, model.libraryGridFocused || gridFocused else { return }
                proxy.scrollTo(id, anchor: .center)
            }
            // 地圖上雙擊一支：捲到它放中間，鍵盤交給清單（方向鍵、空白鍵、P 從這支接著用）。
            // 雙螢幕時清單在另一個視窗也一樣；不換最前面的視窗，播放視窗在最前時快捷鍵本來就給清單。
            .onChange(of: model.gridRevealRequest) { _, request in
                guard let request else { return }
                focusGrid()
                proxy.scrollTo(request.footageID, anchor: .center)
            }
        }
        .background(GridFocusCatcher().allowsHitTesting(false))
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { model.updateGridColumnCount(width: geo.size.width) }
                    .onChange(of: geo.size.width) { _, width in
                        model.updateGridColumnCount(width: width)
                    }
                    .onChange(of: model.isDualScreen) { _, _ in
                        model.updateGridColumnCount(width: geo.size.width)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
                        guard let window = note.object as? NSWindow,
                              window.identifier?.rawValue == AppModel.libraryWindowID else { return }
                        model.updateGridColumnCount(width: geo.size.width)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func gridContextMenu(for item: ScoredFootage) -> some View {
        if item.footage.status == .missing {
            Button(String(localized: "finder.openFolder")) {
                model.openContainingFolder(item.footage)
            }
            // 只刪資料庫紀錄，不碰檔案。點的那支在選取裡就刪選取中所有找不到的，兩筆以上先問。
            let count = model.missingDeleteCount(clicked: item.id)
            Button(
                count > 1
                    ? String(format: String(localized: "missing.deleteMany"), locale: .current, count)
                    : String(localized: "missing.delete"),
                role: .destructive
            ) {
                model.requestDeleteMissing(clicked: item.id)
            }
        } else {
            Button(String(localized: "finder.reveal")) {
                model.revealInFinder(item.footage)
            }
            Menu(String(localized: "openWith.button")) {
                OpenWithMenuContent(footage: item.footage, model: model)
            }
            if model.showsSilentAITagMenu(for: item.footage) {
                Button(String(localized: "ai.tag.batch")) {
                    model.tagGridSelectionWithAI(clicked: item.id)
                }
                .disabled(!model.canStartSilentAI)
                .help(String(localized: "ai.tag.batch.help"))
            }
        }
    }

    private func focusGrid() {
        gridFocused = true
        model.libraryGridFocused = true
        GridFocusCatcher.claimFirstResponder()
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "film.stack")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.secondary)
            Text(emptyTitle)
                .font(.title3.weight(.semibold))
            Text(emptySubtitle)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(40)
    }

    private var emptyTitle: String {
        if model.preference.warehouses.isEmpty {
            return String(localized: "empty.noWarehouses")
        }
        if !model.searchText.isEmpty {
            return String(localized: "empty.noResults")
        }
        if model.sidebarSelection == .collection(.missing) {
            return String(localized: "empty.noMissing")
        }
        return String(localized: "empty.noFootage")
    }

    private var emptySubtitle: String {
        if model.preference.warehouses.isEmpty {
            return String(localized: "empty.noWarehouses.detail")
        }
        if model.sidebarSelection == .collection(.missing) {
            return String(localized: "empty.noMissing.detail")
        }
        if !model.workFolders.isEmpty {
            return String(localized: "empty.noFootage.scoped.detail")
        }
        if model.warehouses.contains(where: \.isReconciling) {
            return String(localized: "empty.reconciling.detail")
        }
        return String(localized: "empty.noFootage.detail")
    }
}

private struct FootageGridOriginsKey: PreferenceKey {
    static var defaultValue: [CGPoint] = []

    static func reduce(value: inout [CGPoint], nextValue: () -> [CGPoint]) {
        value.append(contentsOf: nextValue())
    }
}

private extension View {
    @ViewBuilder
    func mediaFileDrag(enabled: Bool, urls: @escaping () -> [URL]) -> some View {
        if enabled {
            self.simultaneousGesture(
                DragGesture(minimumDistance: 7)
                    .onChanged { _ in
                        MediaFileDrag.beginSession(urls: urls())
                    }
            )
        } else {
            self
        }
    }
}
