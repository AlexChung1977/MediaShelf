import Foundation

public protocol ThumbnailGenerator: Sendable {
    func generate(from data: Data, kind: MediaKind, variant: ThumbVariant) async throws -> Data
}

/// MVP generator: stores a compact sidecar payload (not a real decode pipeline yet).
/// On Apple platforms this can be replaced with ImageIO / AVFoundation.
public struct PlaceholderThumbnailGenerator: ThumbnailGenerator {
    public init() {}

    public func generate(from data: Data, kind: MediaKind, variant: ThumbVariant) async throws -> Data {
        let prefix = data.prefix(64)
        var payload = Data("MSH1".utf8)
        payload.append(contentsOf: withUnsafeBytes(of: UInt32(variant.maxEdge).bigEndian) { Array($0) })
        payload.append(contentsOf: withUnsafeBytes(of: UInt32(kind == .video ? 1 : 0).bigEndian) { Array($0) })
        payload.append(prefix)
        return payload
    }
}

public actor ThumbnailService {
    private let index: MediaIndexStore
    private let cacheDirectory: URL
    private let generator: ThumbnailGenerator
    private var isRunning = false
    /// Assets whose poster record changed since the last `takeUpdatedAssetIDs()`.
    private var updatedAssetIDs = Set<UUID>()

    public init(
        index: MediaIndexStore,
        cacheDirectory: URL,
        generator: ThumbnailGenerator = PlaceholderThumbnailGenerator()
    ) {
        self.index = index
        self.cacheDirectory = cacheDirectory
        self.generator = generator
    }

    public func enqueueVisible(assetIds: [UUID]) async {
        for assetId in assetIds {
            for variant in [ThumbVariant.grid] {
                if await index.thumb(assetId: assetId, variant: variant) == nil {
                    await index.upsertThumb(ThumbRecord(assetId: assetId, variant: variant, status: .pending))
                }
            }
        }
    }

    /// Local videos whose saved thumb is missing or not a JPEG get another pass.
    public func requeueUnusableVideoPosters(
        sourceProvider: @escaping @Sendable (UUID) async -> (any MediaSource)?
    ) async {
        let videos = await index.assets(kind: .video)
        for asset in videos {
            for variant in [ThumbVariant.grid] {
                let existing = await index.thumb(assetId: asset.id, variant: variant)
                // Settle healthy and permanently failed posters from the local index alone.
                // Asking the source first would stat every video on the NAS on each launch.
                if let existing, existing.status == .failed || posterFileIsJPEG(existing) { continue }
                guard let source = await sourceProvider(asset.sourceId),
                      await source.localFileURL(at: asset.relativePath) != nil
                else { continue }
                guard var record = existing else {
                    await index.upsertThumb(ThumbRecord(assetId: asset.id, variant: variant, status: .pending))
                    continue
                }
                record.status = .pending
                record.filePath = nil
                record.updatedAt = Date()
                await index.upsertThumb(record)
            }
        }
    }

    /// One-shot: drop near-black / near-white video posters so a better frame can be picked.
    @discardableResult
    public func requeueBlankVideoPosters(
        sourceProvider: @escaping @Sendable (UUID) async -> (any MediaSource)?
    ) async -> Int {
        var count = 0
        let videos = await index.assets(kind: .video)
        for asset in videos {
            guard let source = await sourceProvider(asset.sourceId),
                  await source.localFileURL(at: asset.relativePath) != nil
            else { continue }
            for variant in [ThumbVariant.grid] {
                guard var record = await index.thumb(assetId: asset.id, variant: variant),
                      record.status == .ready,
                      let path = record.filePath,
                      path.lowercased().hasSuffix(".jpg"),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]),
                      MediaImaging.posterJPEGIsMostlyBlank(data)
                else { continue }
                try? FileManager.default.removeItem(atPath: path)
                record.status = .pending
                record.filePath = nil
                record.updatedAt = Date()
                await index.upsertThumb(record)
                count += 1
            }
        }
        if count > 0 {
            await index.scheduleSave()
        }
        return count
    }

    @discardableResult
    public func processQueue(
        sourceProvider: @escaping @Sendable (UUID) async -> (any MediaSource)?,
        limit: Int = 20,
        variants: Set<ThumbVariant>? = nil,
        videosOnly: Bool = false,
        priorityAssetIDs: Set<UUID> = []
    ) async -> Int {
        guard isRunning == false else { return 0 }
        isRunning = true
        defer { isRunning = false }

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        // Posters from a source that is offline right now stay pending instead of failing, so they
        // are generated once it is back. Those sources are skipped for the rest of this pass, so
        // they can't fill the whole batch and starve reachable sources. Offline sources are never
        // read here: that would dial the NAS on every pass.
        var unreachable = Set<UUID>()
        var jobs: [ThumbWork] = []
        var updated = 0
        for _ in 0..<4 {
            let pending = await index.pendingThumbs(
                limit: limit,
                variants: variants,
                videosOnly: videosOnly,
                priorityAssetIDs: priorityAssetIDs,
                excludingSourceIDs: unreachable
            )
            // Items already queued this pass are still pending until rendered, so skip them.
            let fresh = pending.filter { thumb in
                jobs.contains { $0.record.assetId == thumb.assetId && $0.record.variant == thumb.variant } == false
            }
            guard fresh.isEmpty == false else { break }

            var skippedOfflineSource = false
            for thumb in fresh {
                guard let asset = await index.asset(id: thumb.assetId) else {
                    updated += await mark(thumb, status: .failed, filePath: nil)
                    continue
                }
                guard let source = await sourceProvider(asset.sourceId) else {
                    updated += await mark(thumb, status: .failed, filePath: nil)
                    continue
                }
                let localURL = await source.localFileURL(at: asset.relativePath)
                var inline: Data?
                if localURL == nil {
                    let state = await source.connectionState
                    guard state == .online || state == .degraded else {
                        unreachable.insert(asset.sourceId)
                        skippedOfflineSource = true
                        continue
                    }
                    inline = try? await source.readData(at: asset.relativePath, maxBytes: 1_500_000)
                }
                jobs.append(ThumbWork(record: thumb, asset: asset, localURL: localURL, inlineData: inline))
            }
            // Come back for another pass only when an offline source took slots from this batch.
            guard skippedOfflineSource, jobs.count < limit else { break }
        }
        guard jobs.isEmpty == false || updated > 0 else { return 0 }

        let rendered = await Self.render(jobs, videosOnly: videosOnly, generator: generator)
        for (job, data) in zip(jobs, rendered) {
            if job.asset.kind == .video, job.asset.durationSeconds == nil, let url = job.localURL,
               let info = await MediaImaging.probeVideo(url: url), info.durationSeconds != nil {
                var asset = job.asset
                asset.durationSeconds = info.durationSeconds
                await index.upsertAsset(asset)
            }
            if let data {
                do {
                    let path = try write(data, assetID: job.asset.id, variant: job.record.variant)
                    updated += await mark(job.record, status: .ready, filePath: path)
                } catch {
                    updated += await mark(job.record, status: .failed, filePath: nil)
                }
            } else {
                updated += await mark(job.record, status: .failed, filePath: nil)
            }
        }
        if updated > 0 {
            await index.scheduleSave()
        }
        return updated
    }

    private func mark(_ record: ThumbRecord, status: ThumbStatus, filePath: String?) async -> Int {
        var next = record
        next.status = status
        next.filePath = filePath
        next.updatedAt = Date()
        await index.upsertThumb(next)
        updatedAssetIDs.insert(record.assetId)
        return 1
    }

    /// Returns the assets whose posters changed since the last call, so the UI can refresh just those.
    public func takeUpdatedAssetIDs() -> [UUID] {
        defer { updatedAssetIDs.removeAll() }
        return Array(updatedAssetIDs)
    }

    /// Deletes on-disk thumb files for an asset (recorded paths + conventional names).
    public func purgeFiles(assetId: UUID, recordedPaths: [String] = []) {
        var paths = Set(recordedPaths)
        for variant in [ThumbVariant.grid, ThumbVariant.tiny] {
            for ext in ["jpg", "thumb"] {
                paths.insert(
                    cacheDirectory
                        .appendingPathComponent("\(assetId.uuidString)_\(variant.rawValue).\(ext)")
                        .path
                )
            }
        }
        for path in paths {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Removes thumb files whose asset id is no longer in the library.
    @discardableResult
    public func purgeOrphanFiles(knownAssetIDs: Set<UUID>) -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) else {
            return 0
        }
        var removed = 0
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            // Files are named `<uuid>_<variant>`.
            guard let underscore = name.lastIndex(of: "_") else { continue }
            let idPart = String(name[..<underscore])
            guard let assetId = UUID(uuidString: idPart) else { continue }
            if knownAssetIDs.contains(assetId) { continue }
            try? fm.removeItem(at: file)
            removed += 1
        }
        return removed
    }

    private func write(_ data: Data, assetID: UUID, variant: ThumbVariant) throws -> String {
        let ext = data.starts(with: Data([0xFF, 0xD8])) ? "jpg" : "thumb"
        let fileURL = cacheDirectory.appendingPathComponent("\(assetID.uuidString)_\(variant.rawValue).\(ext)")
        try data.write(to: fileURL, options: .atomic)
        return fileURL.path
    }

    private func posterFileIsJPEG(_ record: ThumbRecord) -> Bool {
        guard record.status == .ready, let path = record.filePath else { return false }
        guard path.lowercased().hasSuffix(".jpg") else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    private static func render(
        _ jobs: [ThumbWork],
        videosOnly: Bool,
        generator: any ThumbnailGenerator
    ) async -> [Data?] {
        let decoded = videosOnly ? await renderVideos(jobs) : await decodeImages(jobs)
        var results: [Data?] = []
        results.reserveCapacity(jobs.count)
        for (job, jpeg) in zip(jobs, decoded) {
            if let jpeg {
                results.append(jpeg)
                continue
            }
            let seed = fallbackBytes(for: job)
            results.append(try? await generator.generate(from: seed, kind: job.asset.kind, variant: job.record.variant))
        }
        return results
    }

    private static func renderVideos(_ jobs: [ThumbWork]) async -> [Data?] {
        let count = jobs.count
        let box = ResultBox(count: count)
        await withTaskGroup(of: (Int, Data?).self) { group in
            var next = 0
            let width = min(2, count)
            func enqueue() {
                guard next < count else { return }
                let index = next
                let job = jobs[index]
                next += 1
                group.addTask {
                    guard let url = job.localURL else { return (index, nil) }
                    let poster = await MediaImaging.videoPosterJPEG(url: url, maxEdge: job.record.variant.maxEdge)
                    return (index, poster)
                }
            }
            for _ in 0..<width { enqueue() }
            for await (index, data) in group {
                box.set(data, at: index)
                enqueue()
            }
        }
        return (0..<count).map { box.get($0) }
    }

    private static func decodeImages(_ jobs: [ThumbWork]) async -> [Data?] {
        let count = jobs.count
        guard count > 0 else { return [] }
        let box = ResultBox(count: count)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    let job = jobs[index]
                    let edge = job.record.variant.maxEdge
                    let jpeg: Data?
                    if let url = job.localURL {
                        jpeg = MediaImaging.thumbnailJPEG(from: url, maxEdge: edge)
                    } else if let data = job.inlineData {
                        jpeg = MediaImaging.thumbnailJPEG(from: data, maxEdge: edge)
                    } else {
                        jpeg = nil
                    }
                    box.set(jpeg, at: index)
                }
                continuation.resume()
            }
        }
        return (0..<count).map { box.get($0) }
    }

    private static func fallbackBytes(for job: ThumbWork) -> Data {
        if let inline = job.inlineData { return Data(inline.prefix(64)) }
        guard let url = job.localURL, let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 64)) ?? Data()
    }

    private struct ThumbWork: Sendable {
        var record: ThumbRecord
        var asset: MediaAsset
        var localURL: URL?
        var inlineData: Data?
    }

    private final class ResultBox: @unchecked Sendable {
        private var values: [Data?]
        private let lock = NSLock()

        init(count: Int) {
            values = Array(repeating: nil, count: count)
        }

        func set(_ data: Data?, at index: Int) {
            lock.lock()
            values[index] = data
            lock.unlock()
        }

        func get(_ index: Int) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return values[index]
        }
    }

    public func thumbURL(assetId: UUID, variant: ThumbVariant) async -> URL? {
        guard let record = await index.thumb(assetId: assetId, variant: variant),
              record.status == .ready
        else { return nil }
        if let path = record.filePath {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        // Shared / migrated libraries may keep an old absolute path; the file still lives here.
        let nameStem = "\(assetId.uuidString)_\(variant.rawValue)"
        for ext in ["jpg", "thumb"] {
            let candidate = cacheDirectory.appendingPathComponent("\(nameStem).\(ext)")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        // While the first NAS sync is still copying, fall back to the Mac-local cache.
        if let local = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MediaShelf/Thumbs", isDirectory: true),
           local.standardizedFileURL != cacheDirectory.standardizedFileURL
        {
            for ext in ["jpg", "thumb"] {
                let candidate = local.appendingPathComponent("\(nameStem).\(ext)")
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }
}
