import SwiftUI
import UniformTypeIdentifiers
import MediaShelfCore
#if os(macOS)
import AppKit
#endif

struct AddSourceView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind: SourceKind = .smb
    @State private var rootURI = "smb://nas.local/media"
    @State private var username = ""
    @State private var password = ""
    @State private var pickingFolder = false

    var body: some View {
        NavigationStack {
            Form {
                Section("基本") {
                    TextField("顯示名稱", text: $name)
                    Picker("類型", selection: $kind) {
                        Text("本機資料夾").tag(SourceKind.localFolder)
                        Text("SMB（區網）").tag(SourceKind.smb)
                        Text("WebDAV（外出）").tag(SourceKind.webdav)
                    }
                    #if os(macOS)
                    .pickerStyle(.radioGroup)
                    #endif
                }

                Section("連線") {
                    if kind == .localFolder {
                        Button {
                            pickLocalFolder()
                        } label: {
                            Label(rootURI.isEmpty ? "選擇資料夾" : "更換資料夾", systemImage: "folder")
                        }
                        if rootURI.isEmpty == false {
                            Text(rootURI)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } else {
                        TextField(uriPlaceholder, text: $rootURI)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                            #if os(macOS)
                            .font(.body.monospaced())
                            #endif
                    }
                    if kind != .localFolder {
                        TextField("帳號", text: $username)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        SecureField("密碼", text: $password)
                    }
                }

                Section {
                    Text(helpText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(ShelfTheme.canvas)
            .preferredColorScheme(.dark)
            .navigationTitle("新增來源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("新增") {
                        Task {
                            await model.addSource(
                                name: name.isEmpty ? defaultName : name,
                                kind: kind,
                                rootURI: rootURI,
                                username: username,
                                password: password
                            )
                        }
                    }
                    .disabled(rootURI.isEmpty)
                }
            }
            .fileImporter(
                isPresented: $pickingFolder,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    _ = url.startAccessingSecurityScopedResource()
                    applyFolder(url)
                }
            }
            .onChange(of: kind) { _, newValue in
                switch newValue {
                case .smb:
                    if rootURI.hasPrefix("http") || rootURI.hasPrefix("/") {
                        rootURI = "smb://nas.local/media"
                    }
                case .webdav:
                    if rootURI.hasPrefix("smb:") || (!rootURI.hasPrefix("http") && !rootURI.isEmpty && kind == .webdav) {
                        rootURI = "https://nas.example.com/webdav/media"
                    }
                    if !rootURI.hasPrefix("http") {
                        rootURI = "https://nas.example.com/webdav/media"
                    }
                case .localFolder:
                    rootURI = ""
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func pickLocalFolder() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "選擇"
        panel.message = "選擇要瀏覽的相片與影片資料夾"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                applyFolder(url)
            }
        }
        #else
        pickingFolder = true
        #endif
    }

    private func applyFolder(_ url: URL) {
        rootURI = url.path
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            name = url.lastPathComponent
        }
    }

    private var uriPlaceholder: String {
        switch kind {
        case .localFolder: return "本機路徑，例如 /Users/me/Pictures"
        case .smb: return "smb://host/share/path"
        case .webdav: return "https://host/webdav/path"
        }
    }

    private var defaultName: String {
        switch kind {
        case .localFolder: return "本機資料夾"
        case .smb: return "NAS · LAN"
        case .webdav: return "NAS · Away"
        }
    }

    private var helpText: String {
        switch kind {
        case .localFolder:
            return "選擇要掃描的資料夾。新增後再按「連線」與「掃描」。"
        case .smb:
            return "家用區網建議使用 SMB。初版內建模擬 transport，接上 AMSMB2 後即可打真 NAS。"
        case .webdav:
            return "外出備援。請優先 HTTPS WebDAV；外網不建議裸奔 SMB。"
        }
    }
}
