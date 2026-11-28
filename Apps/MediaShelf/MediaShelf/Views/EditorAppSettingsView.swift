import SwiftUI
#if os(macOS)
import AppKit
import FramekeepKit
#endif

#if os(macOS)
struct EditorAppSettingsView: View {
    @AppStorage(EditorLauncher.customAppPathKey) private var customPath = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    if let icon = appIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 40, height: 40)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(customPath.isEmpty ? "MediaShelf 剪接" : EditorLauncher.appName)
                            .font(.headline)
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(customPath.isEmpty || EditorLauncher.isInstalled ? Color.secondary : Color.red)
                            .lineLimit(2)
                    }
                    Spacer()
                }
                HStack {
                    Button("選擇軟體…", action: pickApp)
                    Button("改回內建剪接") {
                        customPath = ""
                    }
                    .disabled(customPath.isEmpty)
                }
            } header: {
                Text("剪接軟體")
            } footer: {
                Text("預設用 MediaShelf 內建的剪接。若在這裡選了其他軟體，剪刀按鈕會改開那個軟體。")
            }
            TrimOutputSettingsView()
        }
        .formStyle(.grouped)
    }

    private var appIcon: NSImage? {
        guard let path = resolvedPath else { return nil }
        return NSWorkspace.shared.icon(forFile: path)
    }

    private var resolvedPath: String? {
        if customPath.isEmpty == false { return customPath }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "app.framekeep.Framekeep")?.path
    }

    private var statusText: String {
        if customPath.isEmpty {
            return "預設：MediaShelf 內建剪接"
        }
        return EditorLauncher.isInstalled ? customPath : "找不到 \(customPath)"
    }

    private func pickApp() {
        guard let url = EditorLauncher.pickApp() else { return }
        customPath = url.path
    }
}
#endif
