import SwiftUI

/// Settings → AI 「模型位置」: where local models are kept, and changing it.
struct LocalModelsFolderRow: View {
    @Bindable var model: AppModel

    private var location: LocalModelsLocation { model.localAIModels.location }
    private var isCustom: Bool { model.preference.ai.modelsFolder != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "models.folder.title"))
                .font(.headline)
            HStack(spacing: 6) {
                Image(systemName: location.missingDisk == nil ? "folder" : "externaldrive.badge.xmark")
                    .foregroundStyle(location.missingDisk == nil ? Color.secondary : Color.orange)
                Text(location.url.path)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(location.url.path)
                if !isCustom {
                    Text(String(localized: "models.folder.default"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            if let disk = location.missingDisk {
                note(LocalModelsError.diskMissing(disk).localizedDescription, color: .orange)
            }
            HStack(spacing: 8) {
                Button(String(localized: "models.folder.choose")) {
                    model.chooseModelsFolder()
                }
                .disabled(model.modelsFolderBlock != nil)
                Button(String(localized: "models.folder.reveal")) {
                    model.revealModelsFolder()
                }
                .disabled(location.missingDisk != nil)
                Button(String(localized: "models.folder.reset")) {
                    model.requestModelsFolder(nil)
                }
                .disabled(!isCustom || model.modelsFolderBlock != nil)
            }
            .controlSize(.small)

            if model.activeModelsMove != nil {
                HStack(spacing: 8) {
                    ProgressView(value: model.modelsMoveProgress)
                        .frame(width: 160)
                    Text("\(Int(model.modelsMoveProgress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button(String(localized: "settings.ai.local.cancelButton")) {
                        model.cancelModelsMove()
                    }
                    .controlSize(.small)
                }
                note(String(localized: "models.move.running"))
            } else if let block = model.modelsFolderBlock {
                note(block.message)
            }
            if let notice = model.modelsFolderNotice {
                note(notice.text, color: notice.isError ? .red : .secondary)
            }
            note(String(localized: "models.folder.detail"))
        }
        .confirmationDialog(
            String(localized: "models.move.title"),
            isPresented: Binding(
                get: { model.pendingModelsChange != nil },
                set: { if !$0 { model.pendingModelsChange = nil } }
            ),
            presenting: model.pendingModelsChange
        ) { change in
            Button(String(localized: "models.move.move")) {
                model.moveModels(change)
            }
            Button(String(localized: "models.move.onlyChange")) {
                model.changeModelsFolder(change)
            }
            Button(String(localized: "duplicates.cancel"), role: .cancel) {
                model.pendingModelsChange = nil
            }
        } message: { change in
            Text(String(
                format: String(localized: "models.move.message"),
                locale: .current,
                change.models.map(\.folderName).joined(separator: String(localized: "warehouse.eject.nameSeparator")),
                LocalAIStore.formatted(bytes: change.bytes),
                change.from,
                change.to
            ))
        }
    }

    private func note(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}
