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
                            .foregroundStyle(ShelfTheme.accent)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                                .lineLimit(1)
                            Text(source.kind == .smb ? "LAN · SMB" : source.kind == .webdav ? "外出 · WebDAV" : "本機")
                                .font(.caption2)
                                .foregroundStyle(ShelfTheme.secondaryText)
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
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(ShelfTheme.sidebar)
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
                    .foregroundStyle(selected ? ShelfTheme.accent : ShelfTheme.secondaryText)
                    .frame(width: 18)
                Text(title)
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.white : ShelfTheme.secondaryText)
                Spacer()
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ShelfTheme.secondaryText)
            }
            .frame(maxWidth: .infinity, minHeight: 32)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? ShelfTheme.accent.opacity(0.18) : Color.clear)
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
