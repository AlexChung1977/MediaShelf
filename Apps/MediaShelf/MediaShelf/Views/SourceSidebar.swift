import SwiftUI
import MediaShelfCore

struct SourceSidebar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List(selection: Binding(
            get: { model.showingFavorites ? nil : model.selectedSourceId },
            set: { id in Task { await model.selectSource(id) } }
        )) {
            Section {
                favoriteRow(
                    title: "全部",
                    systemImage: "heart",
                    count: model.favoriteIDs.count,
                    selected: model.showingFavorites && model.selectedFavoriteCategoryId == nil
                ) {
                    Task { await model.showFavorites() }
                }
                ForEach(model.favoriteCategories) { category in
                    favoriteRow(
                        title: category.name,
                        systemImage: "folder",
                        count: category.assetIDs.count,
                        selected: model.showingFavorites && model.selectedFavoriteCategoryId == category.id
                    ) {
                        Task { await model.showFavorites(categoryId: category.id) }
                    }
                    .contextMenu {
                        Button("重新命名") { model.beginRenameCategory(category) }
                        Button("刪除分類", role: .destructive) {
                            model.categoryPendingDeletion = category
                        }
                    }
                }
            } header: {
                HStack {
                    Text("我的最愛")
                    Spacer()
                    Button {
                        model.beginCreateCategory()
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 36, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新增分類")
                }
            }
            Section("來源") {
                ForEach(model.snapshot.sources) { source in
                    HStack {
                        Image(systemName: icon(for: source.kind))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                            Text(source.kind == .smb ? "LAN · SMB" : source.kind == .webdav ? "外出 · WebDAV" : "本機")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Circle()
                            .fill(color(for: model.snapshot.connectionStates[source.id] ?? .idle))
                            .frame(width: 8, height: 8)
                    }
                    .tag(Optional(source.id))
                    .contextMenu {
                        Button("移除", role: .destructive) {
                            model.sourcePendingRemoval = source.id
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("移除", role: .destructive) {
                            model.sourcePendingRemoval = source.id
                        }
                    }
                }
            }
        }
        .modifier(SourceSwipeContainer())
        .navigationTitle("MediaShelf")
    }

    private func favoriteRow(
        title: String,
        systemImage: String,
        count: Int,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "\(systemImage).fill" : systemImage)
                Text(title)
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? Color.accentColor.opacity(0.18) : Color.clear)
    }

private struct SourceSwipeContainer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, *) {
            content.swipeActionsContainer()
        } else {
            content
        }
    }
}

    private func icon(for kind: SourceKind) -> String {
        switch kind {
        case .localFolder: return "folder"
        case .smb: return "network"
        case .webdav: return "globe"
        }
    }

    private func color(for state: ConnectionState) -> Color {
        switch state {
        case .online: return .green
        case .connecting: return .yellow
        case .degraded: return .orange
        case .offline: return .red
        case .idle: return .gray
        }
    }
}
