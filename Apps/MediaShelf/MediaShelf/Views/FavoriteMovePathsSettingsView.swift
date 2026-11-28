import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct FavoriteMovePathsSettingsView: View {
    @ObservedObject private var store = FavoriteMovePathsStore.shared

    var body: some View {
        Form {
            Section {
                if store.paths.isEmpty {
                    Text("尚未設定常用路徑。最多可存 10 個，移動時會出現在選單裡。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(store.paths) { item in
                        FavoriteMovePathEditorRow(
                            item: item,
                            onChangeName: { name in
                                var next = item
                                next.name = name
                                store.update(next)
                            },
                            onPickFolder: { pickFolder(replacing: item.id) },
                            onClear: { store.remove(id: item.id) }
                        )
                    }
                    .onMove(perform: store.move)
                }
            } header: {
                Text("常用移動路徑")
            } footer: {
                Text("播放器與縮圖選單可直接移到這些資料夾。也可隨時選「其他資料夾…」。")
            }

            Section {
                Button("新增路徑…") {
                    pickFolder(replacing: nil)
                }
                .disabled(store.canAdd == false)
            } footer: {
                Text("已用 \(store.paths.count) / \(FavoriteMovePathsStore.maxCount)")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 360)
        .navigationTitle("常用移動路徑")
    }

    private func pickFolder(replacing id: UUID?) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = id == nil ? "新增" : "選擇"
        panel.message = id == nil ? "選擇要加入的常用移動路徑" : "更換這個常用移動路徑"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = url.startAccessingSecurityScopedResource()
        if let id {
            store.setFolder(id: id, url: url)
        } else {
            store.add(name: url.lastPathComponent, path: url.path)
        }
        #endif
    }
}

private struct FavoriteMovePathEditorRow: View {
    let item: FavoriteMovePath
    var onChangeName: (String) -> Void
    var onPickFolder: () -> Void
    var onClear: () -> Void

    @State private var name: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("顯示名稱", text: $name)
                .onAppear { name = item.name }
                .onChange(of: item.name) { _, value in name = value }
                .onSubmit { onChangeName(name) }
                .onChange(of: name) { _, value in
                    if value != item.name { onChangeName(value) }
                }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.path)
                    .font(.caption)
                    .foregroundStyle(item.isAvailable ? Color.secondary : Color.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("選擇…", action: onPickFolder)
                Button("移除", role: .destructive, action: onClear)
            }
        }
        .padding(.vertical, 4)
    }
}
