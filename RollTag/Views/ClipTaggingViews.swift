import SwiftUI

/// Before a run: how many clips, how long, and whether finished ones are done again.
struct ClipTaggingPlanSheet: View {
    @Bindable var model: AppModel
    let plan: ClipTaggingPlan
    @State private var retag = false

    private var todo: Int { plan.clips(retag: retag).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(format: String(localized: "clip.plan.title"), locale: .current, plan.scheme.title))
                .font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text(countText)
                if plan.doneCount > 0 {
                    Text(String(
                        format: String(localized: retag ? "clip.plan.doneAgain" : "clip.plan.doneSkipped"),
                        locale: .current, plan.doneCount
                    ))
                    .foregroundStyle(.secondary)
                }
                if todo > 0 { Text(timeText) }
            }
            .fixedSize(horizontal: false, vertical: true)
            if plan.doneCount > 0 {
                Toggle(String(localized: "clip.plan.retag"), isOn: $retag)
            }
            Text(String(localized: "clip.plan.note"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "clip.cancel"), role: .cancel) {
                    model.clipPlan = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "clip.plan.start")) {
                    model.startClipTagging(retag: retag)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(todo == 0)
                .accessibilityIdentifier("clip.start")
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var countText: String {
        let clips = plan.clips(retag: retag)
        guard !clips.isEmpty else { return String(localized: "clip.plan.allDone") }
        let videos = clips.filter(\.isVideo).count
        return String(
            format: String(localized: "clip.plan.count"), locale: .current, clips.count, clips.count - videos, videos
        )
    }

    private var timeText: String {
        guard let seconds = plan.estimate(retag: retag) else { return String(localized: "clip.plan.noSpeed") }
        return String(format: String(localized: "clip.plan.time"), locale: .current, ClipTaggingCopy.duration(seconds))
    }
}

struct ClipTaggingSummarySheet: View {
    @Bindable var model: AppModel
    let summary: ClipTaggingSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(
                format: String(localized: "clip.summary.title"), locale: .current,
                summary.done, summary.failures.count, summary.left
            ))
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
            if let problem = summary.problem {
                Text(problem)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !summary.failures.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(summary.failures.enumerated()), id: \.offset) { _, failure in
                            Text(String(
                                format: String(localized: "clip.summary.failure"), locale: .current,
                                failure.filename, failure.reason
                            ))
                                .font(.caption)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 140)
            }
            if summary.left > 0 || !summary.failures.isEmpty {
                Text(String(localized: "clip.summary.resume"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if summary.done > 0 {
                    Button(String(localized: "clip.undo.button"), role: .destructive) {
                        model.clipSummary = nil
                        model.undoAIBatch(summary.batch)
                    }
                    .disabled(model.isBusy)
                }
                Spacer()
                Button(String(localized: "clip.summary.keep")) {
                    model.clipSummary = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
