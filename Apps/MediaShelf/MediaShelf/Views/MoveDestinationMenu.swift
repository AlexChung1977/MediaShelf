import SwiftUI

/// Shared destination list for thumbnail / player move actions.
struct MoveDestinationMenuContent: View {
    @ObservedObject private var store = FavoriteMovePathsStore.shared
    var onSelect: (URL) -> Void
    var onBrowse: () -> Void
    var onEditFavorites: (() -> Void)? = nil

    var body: some View {
        let favorites = store.availablePaths
        if favorites.isEmpty == false {
            ForEach(favorites) { item in
                Button(item.displayName) {
                    onSelect(item.url)
                }
            }
            Divider()
        }
        Button("其他資料夾…", action: onBrowse)
        if let onEditFavorites {
            Button("編輯常用路徑…", action: onEditFavorites)
        }
    }
}
