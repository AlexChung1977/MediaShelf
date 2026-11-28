import Foundation

public actor MediaIndexer {
    private let index: MediaIndexStore

    public init(index: MediaIndexStore) {
        self.index = index
    }

    @discardableResult
    public func scan(
        source: any MediaSource,
        recursive: Bool = true,
        onProgress: (@Sendable (ScanProgress) -> Void)? = nil
    ) async throws -> ScanProgress {
        var progress = ScanProgress()
        var keptPaths = Set<String>()

        try await walk(
            source: source,
            relativePath: "",
            recursive: recursive,
            progress: &progress,
            keptPaths: &keptPaths,
            onProgress: onProgress
        )

        let removed = await index.removeMissingAssets(sourceId: source.config.id, keepingPaths: keptPaths)
        progress.removedAssets = removed.count

        var config = source.config
        config.lastScanAt = Date()
        await index.upsertSource(config)
        try await index.save()
        return progress
    }

    /// Indexes media files already listed in one folder. Leaves the rest of the source alone.
    @discardableResult
    public func importEntries(source: any MediaSource, entries: [DirectoryEntry]) async throws -> Int {
        var discovered = 0
        for entry in entries where entry.isDirectory == false {
            // The user moved to another folder or source; stop adding items nobody is looking at.
            if Task.isCancelled { break }
            let kind = MediaKindDetector.detect(fileName: entry.name)
            guard kind != .unknown else { continue }
            if await index.findAsset(sourceId: source.config.id, relativePath: entry.path) != nil {
                continue
            }
            let asset = MediaAsset(
                sourceId: source.config.id,
                relativePath: entry.path,
                displayName: entry.name,
                kind: kind,
                byteSize: entry.byteSize ?? 0,
                modifiedAt: entry.modifiedAt ?? Date()
            )
            await index.upsertAsset(asset)
            await ensureThumbPlaceholders(assetId: asset.id, variants: [.grid])
            discovered += 1
        }
        if discovered > 0 {
            await index.scheduleSave()
        }
        return discovered
    }

    private func walk(
        source: any MediaSource,
        relativePath: String,
        recursive: Bool,
        progress: inout ScanProgress,
        keptPaths: inout Set<String>,
        onProgress: (@Sendable (ScanProgress) -> Void)?
    ) async throws {
        let entries = try await source.listDirectory(at: relativePath)
        for entry in entries {
            progress.scannedFiles += 1
            progress.currentPath = entry.path
            onProgress?(progress)

            if entry.isDirectory {
                if recursive {
                    try await walk(
                        source: source,
                        relativePath: entry.path,
                        recursive: true,
                        progress: &progress,
                        keptPaths: &keptPaths,
                        onProgress: onProgress
                    )
                }
                continue
            }

            let kind = MediaKindDetector.detect(fileName: entry.name)
            guard kind != .unknown else { continue }

            keptPaths.insert(entry.path)
            if var existing = await index.findAsset(sourceId: source.config.id, relativePath: entry.path) {
                existing.byteSize = entry.byteSize ?? existing.byteSize
                existing.modifiedAt = entry.modifiedAt ?? existing.modifiedAt
                existing.kind = kind
                await decorate(&existing, source: source)
                await index.upsertAsset(existing)
                await ensureThumbPlaceholders(assetId: existing.id)
            } else {
                var asset = MediaAsset(
                    sourceId: source.config.id,
                    relativePath: entry.path,
                    displayName: entry.name,
                    kind: kind,
                    byteSize: entry.byteSize ?? 0,
                    modifiedAt: entry.modifiedAt ?? Date()
                )
                await decorate(&asset, source: source)
                await index.upsertAsset(asset)
                await ensureThumbPlaceholders(assetId: asset.id)
                progress.discoveredAssets += 1
            }
        }
    }

    private func decorate(_ asset: inout MediaAsset, source: any MediaSource) async {
        guard let url = await source.localFileURL(at: asset.relativePath) else { return }
        switch asset.kind {
        case .image:
            guard let info = MediaImaging.probeImage(url: url) else { return }
            asset.width = info.pixelWidth
            asset.height = info.pixelHeight
            asset.hdrKind = info.hdrKind
            asset.colorPrimaries = info.colorPrimaries
        case .video:
            guard let info = await MediaImaging.probeVideo(url: url) else { return }
            asset.hdrKind = info.hdrKind
            asset.durationSeconds = info.durationSeconds
        case .unknown:
            break
        }
    }

    private func ensureThumbPlaceholders(assetId: UUID, variants: [ThumbVariant] = ThumbVariant.allCases) async {
        for variant in variants {
            if await index.thumb(assetId: assetId, variant: variant) == nil {
                await index.upsertThumb(ThumbRecord(assetId: assetId, variant: variant, status: .pending))
            }
        }
    }
}
