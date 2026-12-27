import AppKit
import SwiftUI

/// Text the user copies into Claude Desktop / Claude Code. RollTag never edits their config files.
enum MCPSetup {
    static func claudeDesktopJSON(executablePath: String) -> String {
        let object: [String: Any] = [
            "mcpServers": ["rolltag": ["command": executablePath, "args": ["--mcp"]]],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func claudeCodeCommand(executablePath: String) -> String {
        "claude mcp add --scope user rolltag -- \(shellQuoted(executablePath)) --mcp"
    }

    static func shellQuoted(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct MCPSettingsView: View {
    @Bindable var model: AppModel
    @State private var copied: String?

    private var executablePath: String {
        Bundle.main.executableURL?.path ?? "/Applications/RollTag.app/Contents/MacOS/RollTag"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(String(localized: "settings.mcp"))
                    .font(.title2.weight(.semibold))
                detail(String(localized: "settings.mcp.detail"))

                Toggle(String(localized: "settings.mcp.enable"), isOn: Binding(
                    get: { model.preference.mcp.enabled },
                    set: { model.updateMCPEnabled($0) }
                ))
                .toggleStyle(.switch)
                status
                detail(String(localized: "settings.mcp.privacy"))

                Divider()
                Text(String(localized: "settings.mcp.warehouses"))
                    .font(.headline)
                detail(String(localized: "settings.mcp.warehouses.detail"))
                if model.preference.warehouses.isEmpty {
                    detail(String(localized: "settings.mcp.warehouses.empty"))
                }
                ForEach(model.preference.warehouses) { warehouse in
                    Toggle(isOn: Binding(
                        get: { model.preference.mcp.allowedWarehouseIDs.contains(warehouse.id) },
                        set: { model.updateMCPAllowed($0, warehouseID: warehouse.id) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(warehouse.name)
                            Text(warehouse.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .toggleStyle(.switch)
                }

                Divider()
                Toggle(String(localized: "settings.mcp.gps"), isOn: Binding(
                    get: { model.preference.mcp.shareGPS },
                    set: { model.updateMCPShareGPS($0) }
                ))
                .toggleStyle(.switch)
                detail(String(localized: "settings.mcp.gps.detail"))

                Divider()
                Text(String(localized: "settings.mcp.setup"))
                    .font(.headline)
                if executablePath.contains("/AppTranslocation/") {
                    detail(String(localized: "settings.mcp.setup.translocated"))
                        .foregroundStyle(.orange)
                }
                snippet(
                    title: "Claude Desktop",
                    detail: String(localized: "settings.mcp.setup.desktop"),
                    text: MCPSetup.claudeDesktopJSON(executablePath: executablePath)
                )
                snippet(
                    title: "Claude Code",
                    detail: String(localized: "settings.mcp.setup.code"),
                    text: MCPSetup.claudeCodeCommand(executablePath: executablePath)
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 8)
        }
    }

    @ViewBuilder
    private var status: some View {
        switch model.mcp.state {
        case .off:
            detail(String(localized: "settings.mcp.status.off"))
        case .listening:
            detail(String(localized: "settings.mcp.status.on"))
        case .failed(let error):
            HStack {
                Text(message(for: error))
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "settings.mcp.retry")) {
                    model.syncMCPServer()
                }
            }
        }
    }

    private func message(for error: MCPSocketServerError) -> String {
        switch error {
        case .alreadyServing:
            return String(localized: "settings.mcp.status.alreadyServing")
        case .pathTooLong:
            return String(localized: "settings.mcp.status.pathTooLong")
        case .unsafeDirectory:
            return String(localized: "settings.mcp.status.unsafeDirectory")
        case .system(let reason):
            return String(format: String(localized: "settings.mcp.status.failed"), locale: .current, reason)
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func snippet(title: String, detail text: String, text snippet: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(copied == title ? String(localized: "settings.mcp.copied") : String(localized: "settings.mcp.copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    copied = title
                }
            }
            detail(text)
            Text(snippet)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
