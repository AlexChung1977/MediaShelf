import AppKit
import SwiftUI

public extension Notification.Name {
    /// Posted after a trimmed file is written. `object` is the saved file's URL.
    static let framekeepTrimDidSave = Notification.Name("FramekeepTrimDidSave")
}

/// Settings section for where trimmed files are saved. An empty value means the original video's folder.
public struct TrimOutputSettingsView: View {
    @EnvironmentObject private var app: AppState

    public init() {}

    public var body: some View {
        TrimOutputEditor(settings: app.settings)
    }
}

private struct TrimOutputEditor: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Section {
            HStack {
                TextField("留空：存到原始影片所在的資料夾", text: $settings.trimOutputDirectory)
                    .textFieldStyle(.roundedBorder)
                Button("選擇…", action: chooseFolder)
                Button("用原始資料夾") {
                    settings.trimOutputDirectory = ""
                }
                .disabled(trimmedValue.isEmpty)
            }
        } header: {
            Text("剪接輸出")
        } footer: {
            Text("剪完的檔案會存到這個資料夾。留空時存到原始影片所在的資料夾。")
        }
    }

    private var trimmedValue: String {
        settings.trimOutputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "選擇剪接輸出位置"
        panel.prompt = "選擇"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if trimmedValue.isEmpty == false {
            panel.directoryURL = URL(fileURLWithPath: trimmedValue, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.trimOutputDirectory = url.path
    }
}
