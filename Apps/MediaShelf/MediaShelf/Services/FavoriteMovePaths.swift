import Foundation
import SwiftUI

struct FavoriteMovePath: Identifiable, Codable, Equatable, Hashable {
    var id: UUID
    var name: String
    var path: String

    init(id: UUID = UUID(), name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }

    var url: URL { URL(fileURLWithPath: path) }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty == false { return trimmed }
        return (path as NSString).lastPathComponent
    }

    var isAvailable: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

@MainActor
final class FavoriteMovePathsStore: ObservableObject {
    static let shared = FavoriteMovePathsStore()
    static let maxCount = 10
    private static let storageKey = "favoriteMovePaths"

    @Published private(set) var paths: [FavoriteMovePath] = []

    init() {
        load()
    }

    var availablePaths: [FavoriteMovePath] {
        paths.filter(\.isAvailable)
    }

    var canAdd: Bool { paths.count < Self.maxCount }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([FavoriteMovePath].self, from: data)
        else {
            paths = []
            return
        }
        paths = Array(decoded.prefix(Self.maxCount))
    }

    func add(name: String, path: String) {
        guard canAdd else { return }
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPath.isEmpty == false else { return }
        var next = paths
        next.append(FavoriteMovePath(name: name, path: trimmedPath))
        paths = Array(next.prefix(Self.maxCount))
        persist()
    }

    func update(_ item: FavoriteMovePath) {
        guard let index = paths.firstIndex(where: { $0.id == item.id }) else { return }
        paths[index] = item
        persist()
    }

    func setFolder(id: UUID, url: URL, suggestedName: String? = nil) {
        guard let index = paths.firstIndex(where: { $0.id == id }) else { return }
        var item = paths[index]
        item.path = url.path
        if item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            item.name = suggestedName ?? url.lastPathComponent
        }
        paths[index] = item
        persist()
    }

    func remove(id: UUID) {
        paths.removeAll { $0.id == id }
        persist()
    }

    func move(fromOffsets: IndexSet, toOffset: Int) {
        paths.move(fromOffsets: fromOffsets, toOffset: toOffset)
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(paths) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
