import Foundation

/// JSON-file backed index for the MVP (portable, no native SQLite glue required).
/// Can be swapped for SQLite/GRDB without changing call sites.
public actor MediaIndexStore {
    private var sources: [UUID: MediaSourceConfig] = [:]
    private var assets: [UUID: MediaAsset] = [:]
    private var thumbs: [UUID: ThumbRecord] = [:]
    private var favorites: [UUID] = []
    private var favoriteCategories: [FavoriteCategory] = []
    private var inboxCategoryID: UUID?
    private let fileURL: URL?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
    }

    public func load() throws {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data = try Data(contentsOf: fileURL)
        let decoded = try JSONDecoder().decode(Snapshot.self, from: data)
        sources = Dictionary(uniqueKeysWithValues: decoded.sources.map { ($0.id, $0) })
        assets = Dictionary(uniqueKeysWithValues: decoded.assets.map { ($0.id, $0) })
        thumbs = Dictionary(uniqueKeysWithValues: decoded.thumbs.map { ($0.id, $0) })
        favorites = decoded.favorites.filter { assets[$0] != nil }
        favoriteCategories = decoded.favoriteCategories
        inboxCategoryID = decoded.inboxCategoryID
        if favoriteCategories.isEmpty, favorites.isEmpty == false {
            let inbox = FavoriteCategory(name: "未分類", assetIDs: favorites)
            favoriteCategories = [inbox]
            inboxCategoryID = inbox.id
        } else {
            let listed = Set(favoriteCategories.flatMap(\.assetIDs))
            let missing = favorites.filter { listed.contains($0) == false }
            if missing.isEmpty == false {
                let inbox = ensureInbox()
                append(missing, to: inbox)
            }
            for category in favoriteCategories {
                for id in category.assetIDs where favorites.contains(id) == false && assets[id] != nil {
                    favorites.append(id)
                }
            }
        }
        pruneFavorites()
    }

    public func save() throws {
        guard let fileURL else { return }
        pruneFavorites()
        let snapshot = Snapshot(
            sources: Array(sources.values),
            assets: Array(assets.values),
            thumbs: Array(thumbs.values),
            favorites: favorites,
            favoriteCategories: favoriteCategories,
            inboxCategoryID: inboxCategoryID
        )
        let data = try JSONEncoder().encode(snapshot)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }

    // MARK: Sources

    public func upsertSource(_ source: MediaSourceConfig) {
        sources[source.id] = source
    }

    public func thumbFilePaths(sourceId: UUID) -> [String] {
        let assetIds = Set(assets.values.filter { $0.sourceId == sourceId }.map(\.id))
        return thumbs.values.compactMap { record in
            guard assetIds.contains(record.assetId), let path = record.filePath else { return nil }
            return path
        }
    }

    public func deleteSource(id: UUID) {
        sources.removeValue(forKey: id)
        let assetIds = assets.values.filter { $0.sourceId == id }.map(\.id)
        let removed = Set(assetIds)
        for assetId in assetIds {
            assets.removeValue(forKey: assetId)
        }
        thumbs = thumbs.filter { removed.contains($0.value.assetId) == false }
        for assetId in removed {
            forgetAsset(assetId)
        }
    }

    public func allSources() -> [MediaSourceConfig] {
        sources.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func source(id: UUID) -> MediaSourceConfig? {
        sources[id]
    }

    // MARK: Assets

    public func upsertAsset(_ asset: MediaAsset) {
        assets[asset.id] = asset
    }

    public func asset(id: UUID) -> MediaAsset? {
        assets[id]
    }

    public func assets(sourceId: UUID? = nil, kind: MediaKind? = nil, pathPrefix: String? = nil) -> [MediaAsset] {
        assets.values.filter { asset in
            if let sourceId, asset.sourceId != sourceId { return false }
            if let kind, asset.kind != kind { return false }
            if let pathPrefix {
                if pathPrefix.isEmpty { return true }
                return asset.relativePath == pathPrefix
                    || asset.relativePath.hasPrefix(pathPrefix + "/")
            }
            return true
        }
        .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    public func findAsset(sourceId: UUID, relativePath: String) -> MediaAsset? {
        assets.values.first { $0.sourceId == sourceId && $0.relativePath == relativePath }
    }

    public func removeMissingAssets(sourceId: UUID, keepingPaths: Set<String>) {
        let stale = assets.values.filter { $0.sourceId == sourceId && keepingPaths.contains($0.relativePath) == false }
        for asset in stale {
            assets.removeValue(forKey: asset.id)
            thumbs = thumbs.filter { $0.value.assetId != asset.id }
            forgetAsset(asset.id)
        }
    }

    public func removeAsset(id: UUID) -> [String] {
        assets.removeValue(forKey: id)
        let paths = thumbs.values.compactMap { record -> String? in
            guard record.assetId == id else { return nil }
            return record.filePath
        }
        thumbs = thumbs.filter { $0.value.assetId != id }
        forgetAsset(id)
        return paths
    }

    // MARK: Favorites

    public func favoriteIDs() -> [UUID] {
        favorites
    }

    public func allFavoriteCategories() -> [FavoriteCategory] {
        favoriteCategories
    }

    public func categoryAssetIDs(_ categoryId: UUID) -> [UUID] {
        favoriteCategories.first { $0.id == categoryId }?.assetIDs ?? []
    }

    public func isFavorite(_ assetId: UUID) -> Bool {
        favorites.contains(assetId)
    }

    /// Adds to `categoryId`, or to 未分類 when that is nil. A favorite with no category is removed from every category.
    @discardableResult
    public func toggleFavorite(assetId: UUID, categoryId: UUID? = nil) -> Bool {
        guard assets[assetId] != nil else { return false }
        if favorites.contains(assetId), categoryId == nil {
            for index in favoriteCategories.indices {
                favoriteCategories[index].assetIDs.removeAll { $0 == assetId }
            }
            favorites.removeAll { $0 == assetId }
            return false
        }
        let target = categoryId ?? ensureInbox()
        return setMembership(assetId: assetId, categoryId: target, included: true)
    }

    @discardableResult
    public func setMembership(assetId: UUID, categoryId: UUID, included: Bool) -> Bool {
        guard assets[assetId] != nil else { return false }
        guard let index = favoriteCategories.firstIndex(where: { $0.id == categoryId }) else {
            return favorites.contains(assetId)
        }
        if included {
            if favoriteCategories[index].assetIDs.contains(assetId) == false {
                favoriteCategories[index].assetIDs.insert(assetId, at: 0)
            }
            if favorites.contains(assetId) == false {
                favorites.insert(assetId, at: 0)
            }
        } else {
            favoriteCategories[index].assetIDs.removeAll { $0 == assetId }
            if favoriteCategories.contains(where: { $0.assetIDs.contains(assetId) }) == false {
                favorites.removeAll { $0 == assetId }
            }
        }
        return favorites.contains(assetId)
    }

    @discardableResult
    public func addCategory(name: String) -> FavoriteCategory? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let category = FavoriteCategory(name: trimmed)
        favoriteCategories.append(category)
        return category
    }

    public func renameCategory(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false,
              let index = favoriteCategories.firstIndex(where: { $0.id == id })
        else { return }
        favoriteCategories[index].name = trimmed
    }

    public func deleteCategory(id: UUID) {
        guard let index = favoriteCategories.firstIndex(where: { $0.id == id }) else { return }
        let orphaned = favoriteCategories[index].assetIDs
        favoriteCategories.remove(at: index)
        if inboxCategoryID == id {
            inboxCategoryID = nil
        }
        let homeless = orphaned.filter { assetId in
            favoriteCategories.contains { $0.assetIDs.contains(assetId) } == false
        }
        guard homeless.isEmpty == false else { return }
        append(homeless, to: ensureInbox())
    }

    private func ensureInbox() -> UUID {
        if let inboxCategoryID, favoriteCategories.contains(where: { $0.id == inboxCategoryID }) {
            return inboxCategoryID
        }
        if let existing = favoriteCategories.first(where: { $0.name == "未分類" }) {
            inboxCategoryID = existing.id
            return existing.id
        }
        let created = FavoriteCategory(name: "未分類")
        favoriteCategories.insert(created, at: 0)
        inboxCategoryID = created.id
        return created.id
    }

    private func append(_ assetIDs: [UUID], to categoryId: UUID) {
        guard let index = favoriteCategories.firstIndex(where: { $0.id == categoryId }) else { return }
        for assetId in assetIDs where favoriteCategories[index].assetIDs.contains(assetId) == false {
            favoriteCategories[index].assetIDs.insert(assetId, at: 0)
        }
    }

    private func forgetAsset(_ id: UUID) {
        favorites.removeAll { $0 == id }
        for index in favoriteCategories.indices {
            favoriteCategories[index].assetIDs.removeAll { $0 == id }
        }
    }

    private func pruneFavorites() {
        let known = Set(assets.keys)
        favorites.removeAll { known.contains($0) == false }
        for index in favoriteCategories.indices {
            favoriteCategories[index].assetIDs.removeAll { known.contains($0) == false }
        }
    }

    // MARK: Thumbs

    public func upsertThumb(_ thumb: ThumbRecord) {
        thumbs[thumb.id] = thumb
    }

    public func thumb(assetId: UUID, variant: ThumbVariant) -> ThumbRecord? {
        thumbs.values.first { $0.assetId == assetId && $0.variant == variant }
    }

    public func pendingThumbs(
        limit: Int = 50,
        variants: Set<ThumbVariant>? = nil,
        videosOnly: Bool? = nil,
        priorityAssetIDs: Set<UUID> = []
    ) -> [ThumbRecord] {
        Array(
            thumbs.values
                .filter { record in
                    guard record.status == .pending else { return false }
                    if let variants, variants.contains(record.variant) == false { return false }
                    if let videosOnly {
                        let isVideo = assets[record.assetId]?.kind == .video
                        if isVideo != videosOnly { return false }
                    }
                    return true
                }
                .sorted { lhs, rhs in
                    func rank(_ variant: ThumbVariant) -> Int {
                        switch variant {
                        case .grid: return 0
                        case .tiny: return 1
                        case .preview: return 2
                        }
                    }
                    let leftPriority = priorityAssetIDs.contains(lhs.assetId) ? 0 : 1
                    let rightPriority = priorityAssetIDs.contains(rhs.assetId) ? 0 : 1
                    if leftPriority != rightPriority { return leftPriority < rightPriority }
                    if rank(lhs.variant) != rank(rhs.variant) {
                        return rank(lhs.variant) < rank(rhs.variant)
                    }
                    return lhs.updatedAt < rhs.updatedAt
                }
                .prefix(limit)
        )
    }

    private struct Snapshot: Codable {
        var sources: [MediaSourceConfig]
        var assets: [MediaAsset]
        var thumbs: [ThumbRecord]
        var favorites: [UUID]
        var favoriteCategories: [FavoriteCategory]
        var inboxCategoryID: UUID?

        enum CodingKeys: String, CodingKey {
            case sources, assets, thumbs, favorites, favoriteCategories, inboxCategoryID
        }

        init(
            sources: [MediaSourceConfig],
            assets: [MediaAsset],
            thumbs: [ThumbRecord],
            favorites: [UUID],
            favoriteCategories: [FavoriteCategory] = [],
            inboxCategoryID: UUID? = nil
        ) {
            self.sources = sources
            self.assets = assets
            self.thumbs = thumbs
            self.favorites = favorites
            self.favoriteCategories = favoriteCategories
            self.inboxCategoryID = inboxCategoryID
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            sources = try container.decode([MediaSourceConfig].self, forKey: .sources)
            assets = try container.decode([MediaAsset].self, forKey: .assets)
            thumbs = try container.decode([ThumbRecord].self, forKey: .thumbs)
            favorites = try container.decodeIfPresent([UUID].self, forKey: .favorites) ?? []
            favoriteCategories = try container.decodeIfPresent([FavoriteCategory].self, forKey: .favoriteCategories) ?? []
            inboxCategoryID = try container.decodeIfPresent(UUID.self, forKey: .inboxCategoryID)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(sources, forKey: .sources)
            try container.encode(assets, forKey: .assets)
            try container.encode(thumbs, forKey: .thumbs)
            try container.encode(favorites, forKey: .favorites)
            try container.encode(favoriteCategories, forKey: .favoriteCategories)
            try container.encodeIfPresent(inboxCategoryID, forKey: .inboxCategoryID)
        }
    }
}
