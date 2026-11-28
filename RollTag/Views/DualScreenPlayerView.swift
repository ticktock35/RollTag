import SwiftUI

struct ItineraryOrPlayerView: View {
    @Bindable var model: AppModel
    var showsMap: Bool

    var body: some View {
        if showsMap {
            ItineraryMapView(model: model)
                .id(model.currentItinerary?.id)
        } else {
            PlayerPaneView(model: model)
        }
    }
}

struct DualScreenPlayerView: View {
    @Bindable var model: AppModel

    private var showsMap: Bool {
        ItineraryPlayerPlacement.primaryShowsMap(
            isItinerary: model.isShowingItineraryMap,
            isDualScreen: model.isDualScreen,
            mapOnPrimary: model.dualScreenItineraryMapOnPrimary
        )
    }

    var body: some View {
        ZStack {
            HSplitView {
                ItineraryOrPlayerView(model: model, showsMap: showsMap)
                    .frame(minWidth: 360, minHeight: 240)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                InspectorView(model: model)
                    .frame(minWidth: 220, idealWidth: 320, maxWidth: 640)
                    .frame(maxHeight: .infinity)
            }
            if model.playback.isFullscreen, !model.dualScreenItineraryMapOnPrimary {
                FullscreenPlayerView(model: model)
                    .ignoresSafeArea()
                    .zIndex(20)
            }
        }
        .frame(minWidth: 720, minHeight: 420)
        .background(WindowIDMarker(id: AppModel.playerStageWindowID))
        .onAppear {
            model.notePlayerStageAppeared()
        }
        .onDisappear {
            model.notePlayerStageClosed()
        }
    }
}
