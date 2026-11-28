import SwiftUI
import MediaShelfCore
#if os(macOS)
import FramekeepKit
#endif

enum SidebarPart {
    case combined
    case sources
    case favorites
}

struct SourceSidebar: View {
    var part: SidebarPart = .combined
    var showsFavoriteHeader = true
    @EnvironmentObject private var model: AppModel
    #if os(macOS)
    @EnvironmentObject private var framekeep: AppState
    #endif

    var body: some View {
        // Rows are buttons with their own highlight rather than List selection: a click always
        // reaches `chooseSource`, including a click on the source that is already selected.
        List {
            if part != .favorites {
                sourcesSection
            }
            if part != .sources {
                if showsFavoriteHeader {
                    favoritesSection
                } else {
                    favoritesRows
                }
            }
        }
        .modifier(SourceSwipeContainer())
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(ShelfTheme.sidebar)
        .navigationTitle(part == .favorites ? "" : "MediaShelf")
    }

    private var sourcesSection: some View {
        Section("來源") {
                ForEach(model.snapshot.sources) { source in
                    let selected = model.showingFavorites == false && model.selectedSourceId == source.id
                    Button {
                        chooseSource(source.id)
                    } label: {
                        HStack {
                            Image(systemName: icon(for: source.kind))
                                .foregroundStyle(ShelfTheme.accent)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name)
                                    .lineLimit(1)
                                    .foregroundStyle(selected ? Color.white : Color.primary)
                                Text(source.kind == .smb ? "LAN · SMB" : source.kind == .webdav ? "外出 · WebDAV" : "本機")
                                    .font(.caption2)
                                    .foregroundStyle(ShelfTheme.secondaryText)
                            }
                            Spacer()
                            Circle()
                                .fill(color(for: model.snapshot.connectionStates[source.id] ?? .idle))
                                .frame(width: 8, height: 8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(selected ? ShelfTheme.accent.opacity(0.18) : Color.clear)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("移除", role: .destructive) {
                            model.sourcePendingRemoval = source.id
                        }
                    }
                    .contextMenu {
                        Button("移除", role: .destructive) {
                            model.sourcePendingRemoval = source.id
                        }
                        Divider()
                        Button("上移") { shiftSource(source.id, by: -1) }
                            .disabled(sourceIndex(source.id) == 0)
                        Button("下移") { shiftSource(source.id, by: 1) }
                            .disabled(sourceIndex(source.id) == model.snapshot.sources.count - 1)
                    }
                }
                .onMove { offsets, destination in
                    model.moveSources(from: offsets, to: destination)
                }
            }
    }

    private var favoritesSection: some View {
        Section {
            favoritesRows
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
    }

    @ViewBuilder
    private var favoritesRows: some View {
        favoriteRow(
                    title: "全部",
                    systemImage: "heart",
                    count: model.favoriteIDs.count,
                    selected: model.showingFavorites && model.selectedFavoriteCategoryId == nil
                ) {
                    showThumbnails()
                    Task { await model.showFavorites() }
                }
                ForEach(model.favoriteCategories) { category in
                    favoriteRow(
                        title: category.name,
                        systemImage: "folder",
                        count: category.assetIDs.count,
                        selected: model.showingFavorites && model.selectedFavoriteCategoryId == category.id
                    ) {
                        showThumbnails()
                        Task { await model.showFavorites(categoryId: category.id) }
                    }
                    .contextMenu {
                        Button("重新命名") { model.beginRenameCategory(category) }
                        Button("刪除分類", role: .destructive) {
                            model.categoryPendingDeletion = category
                        }
                    }
                }
    }

    private func sourceIndex(_ id: UUID) -> Int {
        model.snapshot.sources.firstIndex { $0.id == id } ?? 0
    }

    private func shiftSource(_ id: UUID, by delta: Int) {
        let index = sourceIndex(id)
        let destination = index + delta
        guard model.snapshot.sources.indices.contains(destination) else { return }
        var ids = model.snapshot.sources.map(\.id)
        let moved = ids.remove(at: index)
        ids.insert(moved, at: destination)
        model.moveSources(ids: ids)
    }

    private func chooseSource(_ id: UUID) {
        #if os(macOS)
        HangRecorder.shared.note("click source \(model.snapshot.sources.first { $0.id == id }?.name ?? id.uuidString)")
        #endif
        showThumbnails()
        if model.showingFavorites == false, model.selectedSourceId == id {
            Task { await model.reloadSelectedSource() }
        } else {
            model.setSourceSelection(id)
            Task { await model.selectSource(id) }
        }
    }

    private func showThumbnails() {
        #if os(macOS)
        framekeep.showThumbnails()
        #endif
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