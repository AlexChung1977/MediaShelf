import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MediaShelfCore

final class MediaShelfCoreTests: XCTestCase {
    func testMediaKindDetection() {
        XCTAssertEqual(MediaKindDetector.detect(fileName: "a.JPG"), .image)
        XCTAssertEqual(MediaKindDetector.detect(fileName: "b.heic"), .image)
        XCTAssertEqual(MediaKindDetector.detect(fileName: "c.mp4"), .video)
        XCTAssertEqual(MediaKindDetector.detect(fileName: "clip.MOV"), .video)
        XCTAssertEqual(MediaKindDetector.detect(fileName: "readme.txt"), .unknown)
    }

    func testBlankPosterDetection() {
        XCTAssertTrue(MediaImaging.isMostlyBlank(solidImage(gray: 0)))
        XCTAssertTrue(MediaImaging.isMostlyBlank(solidImage(gray: 255)))
        XCTAssertFalse(MediaImaging.isMostlyBlank(checkerImage()))
    }

    private func solidImage(gray: UInt8) -> CGImage {
        let edge = 64
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: edge,
            height: edge,
            bitsPerComponent: 8,
            bytesPerRow: edge * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: CGFloat(gray) / 255, green: CGFloat(gray) / 255, blue: CGFloat(gray) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: edge, height: edge))
        return context.makeImage()!
    }

    private func checkerImage() -> CGImage {
        let edge = 64
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: edge,
            height: edge,
            bitsPerComponent: 8,
            bytesPerRow: edge * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        for y in 0..<edge {
            for x in 0..<edge {
                let on = ((x / 8) + (y / 8)) % 2 == 0
                let v: CGFloat = on ? 0.05 : 0.95
                context.setFillColor(red: v, green: on ? 0.2 : 0.7, blue: on ? 0.9 : 0.1, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return context.makeImage()!
    }

    func testDeferredIndexSaveWritesOnFlush() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-index-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("index.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MediaIndexStore(fileURL: file)
        await store.scheduleSave(after: .seconds(60))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "deferred save should not write immediately")

        try await store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "flush should write the index now")
    }

    func testSaveSoonWaitsForQuietThenWritesOnce() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-savesoon-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("index.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MediaIndexStore(fileURL: file)
        await store.saveSoon(after: .seconds(60))
        await store.saveSoon(after: .seconds(60))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "burst of changes should not write yet")

        try await store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "flush should write the coalesced index")
    }

    func testLoadDropsNonGridThumbRecords() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-thumbs-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("index.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let assetID = UUID()
        let writer = MediaIndexStore(fileURL: file)
        await writer.upsertThumb(ThumbRecord(assetId: assetID, variant: .grid, status: .pending))
        await writer.upsertThumb(ThumbRecord(assetId: assetID, variant: .tiny, status: .pending))
        try await writer.save()

        let reader = MediaIndexStore(fileURL: file)
        try await reader.load()
        let grid = await reader.thumb(assetId: assetID, variant: .grid)
        let tiny = await reader.thumb(assetId: assetID, variant: .tiny)
        XCTAssertNotNil(grid)
        XCTAssertNil(tiny, "tiny records are never generated or shown and should be dropped on load")
    }

    func testPathLookupFollowsMovesAndRemovals() async throws {
        let store = MediaIndexStore(fileURL: nil)
        let sourceID = UUID()
        var asset = MediaAsset(sourceId: sourceID, relativePath: "a/one.mp4", displayName: "one.mp4", kind: .video, byteSize: 1, modifiedAt: Date())
        await store.upsertAsset(asset)
        let found = await store.findAsset(sourceId: sourceID, relativePath: "a/one.mp4")
        XCTAssertEqual(found?.id, asset.id)

        asset.relativePath = "b/one.mp4"
        await store.upsertAsset(asset)
        let oldPath = await store.findAsset(sourceId: sourceID, relativePath: "a/one.mp4")
        let newPath = await store.findAsset(sourceId: sourceID, relativePath: "b/one.mp4")
        XCTAssertNil(oldPath, "a moved asset should no longer be found at its old path")
        XCTAssertEqual(newPath?.id, asset.id)

        _ = await store.removeAsset(id: asset.id)
        let removed = await store.findAsset(sourceId: sourceID, relativePath: "b/one.mp4")
        XCTAssertNil(removed)
    }

    func testHealthyPostersDoNotAskTheSourceOnEveryLaunch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-requeue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = CountingSource(config: MediaSourceConfig(name: "Test", kind: .localFolder, rootURI: "/tmp"))
        let sourceID = source.config.id
        let store = MediaIndexStore(fileURL: dir.appendingPathComponent("index.json"))

        func video(_ name: String) -> MediaAsset {
            MediaAsset(
                sourceId: sourceID,
                relativePath: name,
                displayName: name,
                kind: .video,
                byteSize: 1,
                modifiedAt: Date()
            )
        }
        let healthy = video("healthy.mp4")
        let failed = video("failed.mp4")
        let unposted = video("unposted.mp4")
        for asset in [healthy, failed, unposted] { await store.upsertAsset(asset) }

        let poster = dir.appendingPathComponent("poster.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: poster)
        await store.upsertThumb(ThumbRecord(assetId: healthy.id, variant: .grid, status: .ready, filePath: poster.path))
        await store.upsertThumb(ThumbRecord(assetId: failed.id, variant: .grid, status: .failed))

        let service = ThumbnailService(index: store, cacheDirectory: dir.appendingPathComponent("Thumbs"))
        await service.requeueUnusableVideoPosters(sourceProvider: { id in id == sourceID ? source : nil })

        let lookups = await source.localLookups
        XCTAssertEqual(lookups, 1, "only the video without a poster record should ask the source")
        let healthyStatus = await store.thumb(assetId: healthy.id, variant: .grid)?.status
        let unpostedStatus = await store.thumb(assetId: unposted.id, variant: .grid)?.status
        XCTAssertEqual(healthyStatus, .ready)
        XCTAssertEqual(unpostedStatus, .pending)
    }

    func testSMBLocationParsing() throws {
        let loc = try SMBLocation.parse(uri: "smb://nas.local/media/Photos")
        XCTAssertEqual(loc.host, "nas.local")
        XCTAssertEqual(loc.share, "media")
        XCTAssertEqual(loc.pathInsideShare, "Photos")
    }

    func testSimulatedSMBScanAndThumbs() async throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-test-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let smb = try await library.addSource(
            name: "NAS · LAN (Test)",
            kind: .smb,
            rootURI: "smb://nas.local/media",
            username: "demo",
            password: "demo"
        )
        try await library.connect(sourceId: smb.id)
        let progress = try await library.scan(sourceId: smb.id)
        XCTAssertGreaterThan(progress.scannedFiles, 0)

        await library.processThumbnails()
        let assets = await library.snapshot(sourceId: smb.id).assets
        XCTAssertFalse(assets.isEmpty)
        XCTAssertTrue(assets.contains { $0.kind == .image })
        XCTAssertTrue(assets.contains { $0.kind == .video })

        guard let first = assets.first else {
            return XCTFail("expected assets")
        }
        let thumb = await library.thumbPath(assetId: first.id, variant: .grid)
        XCTAssertNotNil(thumb)
    }

    func testLocalFolderSource() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let imageURL = folder.appendingPathComponent("shot.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: imageURL)

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let source = try await library.addSource(
            name: "Temp",
            kind: .localFolder,
            rootURI: folder.path
        )
        try await library.connect(sourceId: source.id)
        let progress = try await library.scan(sourceId: source.id)
        XCTAssertEqual(progress.discoveredAssets, 1)
        let assets = await library.snapshot(sourceId: source.id).assets
        XCTAssertEqual(assets.first?.displayName, "shot.jpg")

        try await library.removeSource(id: source.id)
        let remaining = await library.snapshot().sources
        XCTAssertFalse(remaining.contains { $0.id == source.id })
        let leftover = await library.snapshot(sourceId: source.id).assets
        XCTAssertTrue(leftover.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageURL.path))
    }

    func testFavoritesPersistAndIgnoreLegacyIndex() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-fav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: folder.appendingPathComponent("shot.jpg"))

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-fav-idx-\(UUID().uuidString)", isDirectory: true)
        let legacy = """
        {"sources":[],"assets":[],"thumbs":[]}
        """
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: support.appendingPathComponent("index.json"))

        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let loaded = await library.favoriteAssets()
        XCTAssertTrue(loaded.isEmpty)

        let source = try await library.addSource(name: "Fav", kind: .localFolder, rootURI: folder.path)
        try await library.connect(sourceId: source.id)
        _ = try await library.scan(sourceId: source.id)
        let asset = await library.snapshot(sourceId: source.id).assets[0]
        let added = try await library.toggleFavorite(assetId: asset.id)
        XCTAssertTrue(added)

        let reloaded = LibraryService(supportDirectory: support)
        try await reloaded.bootstrap()
        let favorites = await reloaded.favoriteAssets()
        XCTAssertEqual(favorites.map(\.id), [asset.id])
        let removed = try await reloaded.toggleFavorite(assetId: asset.id)
        XCTAssertFalse(removed)
        let empty = await reloaded.favoriteAssets()
        XCTAssertTrue(empty.isEmpty)
    }

    func testFavoriteCategoriesKeepSharedItems() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-cat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shot = folder.appendingPathComponent("shot.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: shot)

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-cat-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        // Favorites only apply to items inside a library source.
        _ = try await library.addSource(name: "Cat", kind: .localFolder, rootURI: folder.path)
        let asset = try await library.adoptFile(at: shot)
        let travel = try await library.addFavoriteCategory(name: "旅行")
        let family = try await library.addFavoriteCategory(name: "家人")
        let travelCategory = try XCTUnwrap(travel)
        let familyCategory = try XCTUnwrap(family)
        let travelId = travelCategory.id
        let familyId = familyCategory.id
        _ = try await library.setFavoriteMembership(assetId: asset.id, categoryId: travelId, included: true)
        _ = try await library.setFavoriteMembership(assetId: asset.id, categoryId: familyId, included: true)

        let inTravel = await library.favoriteAssets(categoryId: travelId)
        XCTAssertEqual(inTravel.map(\.id), [asset.id])
        try await library.deleteFavoriteCategory(id: familyId)
        let stillTravel = await library.favoriteAssets(categoryId: travelId)
        XCTAssertEqual(stillTravel.map(\.id), [asset.id])
        let names = await library.favoriteCategories().map(\.name)
        XCTAssertFalse(names.contains("未分類"))

        try await library.deleteFavoriteCategory(id: travelId)
        let inbox = await library.favoriteCategories().first { $0.name == "未分類" }
        XCTAssertEqual(inbox?.assetIDs, [asset.id])
        let all = await library.favoriteAssets()
        XCTAssertEqual(all.map(\.id), [asset.id])
    }

    func testAdoptFileIndexesOnlyThatFile() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-adopt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shot = folder.appendingPathComponent("shot.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: shot)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: folder.appendingPathComponent("other.jpg"))

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-adopt-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let source = try await library.addSource(name: "Album", kind: .localFolder, rootURI: folder.path)
        let asset = try await library.adoptFile(at: shot)
        XCTAssertEqual(asset.sourceId, source.id)
        let names = await library.snapshot(sourceId: asset.sourceId).assets.map(\.displayName)
        XCTAssertEqual(names, ["shot.jpg"])
        let again = try await library.adoptFile(at: shot)
        XCTAssertEqual(again.id, asset.id)
    }

    func testPruneSkipsSourceWhoseRootIsOffline() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-prune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shot = folder.appendingPathComponent("shot.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: shot)

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-prune-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        _ = try await library.addSource(name: "Prune", kind: .localFolder, rootURI: folder.path)
        let asset = try await library.adoptFile(at: shot)

        // A deleted file is pruned…
        try FileManager.default.removeItem(at: shot)
        let removed = try await library.pruneMissingAssets()
        XCTAssertEqual(removed, 1)

        // …but an unreachable root (unmounted NAS) must never wipe the index.
        let again = try await library.adoptFile(at: {
            let url = folder.appendingPathComponent("again.jpg")
            try? Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: url)
            return url
        }())
        try FileManager.default.removeItem(at: folder)
        let skipped = try await library.pruneMissingAssets()
        XCTAssertEqual(skipped, 0)
        let kept = await library.snapshot().assets.map(\.id)
        XCTAssertTrue(kept.contains(again.id))
        XCTAssertFalse(kept.contains(asset.id))
    }

    func testMoveReportsByteProgress() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-move-\(UUID().uuidString)", isDirectory: true)
        let destination = folder.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let payload = Data(repeating: 0xAB, count: 1_000_000)
        let file = folder.appendingPathComponent("clip.mp4")
        try payload.write(to: file)

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-move-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        _ = try await library.addSource(name: "Move", kind: .localFolder, rootURI: folder.path)
        let asset = try await library.adoptFile(at: file)

        let box = ProgressBox()
        let moved = try await library.moveAssets([asset.id], to: destination) { progress in
            box.record(progress)
        }
        XCTAssertEqual(moved, 1)
        let last = try XCTUnwrap(box.last)
        XCTAssertEqual(last.bytesTotal, 1_000_000)
        XCTAssertEqual(last.bytesDone, 1_000_000)
        XCTAssertEqual(last.fraction, 1, accuracy: 0.0001)
        XCTAssertEqual(last.completedFiles, 1)
        XCTAssertTrue(last.isFinished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("clip.mp4")), payload)
    }

    /// A favorited file moved to another folder inside the same library keeps its id and favorite.
    func testMoveWithinLibraryKeepsFavorite() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-fav-move-\(UUID().uuidString)", isDirectory: true)
        let destination = folder.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("clip.mp4")
        try Data(repeating: 0xCD, count: 4_096).write(to: file)

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-fav-move-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        _ = try await library.addSource(name: "Fav", kind: .localFolder, rootURI: folder.path)
        let asset = try await library.adoptFile(at: file)
        _ = try await library.toggleFavorite(assetId: asset.id)

        let moved = try await library.moveAssets([asset.id], to: destination)
        XCTAssertEqual(moved, 1)

        let favorites = await library.favoriteIDs()
        XCTAssertTrue(favorites.contains(asset.id), "moving a favorite within the library must not drop it")
        let indexed = await library.snapshot().assets.first { $0.id == asset.id }
        XCTAssertEqual(indexed?.relativePath, "dest/clip.mp4")
    }

    /// Moves across two volumes (a temporary disk image) so the chunked copy path is exercised.
    func testMoveAcrossVolumesStreamsBytesAndRemovesSource() async throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-xvol-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let image = work.appendingPathComponent("target.dmg")
        let mount = work.appendingPathComponent("mnt", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)

        func run(_ args: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        guard try run(["create", "-size", "64m", "-fs", "HFS+", "-volname", "MSX", image.path]) == 0,
              try run(["attach", image.path, "-mountpoint", mount.path, "-nobrowse"]) == 0
        else {
            throw XCTSkip("hdiutil is unavailable in this environment")
        }
        defer { _ = try? run(["detach", mount.path, "-force"]) }

        let source = work.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let payload = Data((0..<(20 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let file = source.appendingPathComponent("big.mp4")
        try payload.write(to: file)

        let support = work.appendingPathComponent("idx", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        _ = try await library.addSource(name: "Src", kind: .localFolder, rootURI: source.path)
        let asset = try await library.adoptFile(at: file)

        let box = ProgressBox()
        let moved = try await library.moveAssets([asset.id], to: mount) { box.record($0) }
        XCTAssertEqual(moved, 1)
        let last = try XCTUnwrap(box.last)
        XCTAssertEqual(last.bytesDone, Int64(payload.count))
        XCTAssertEqual(last.fraction, 1, accuracy: 0.0001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "source must be removed after a verified copy")
        XCTAssertEqual(try Data(contentsOf: mount.appendingPathComponent("big.mp4")), payload)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: mount.path).filter { $0.contains("partial") }
        XCTAssertTrue(leftovers.isEmpty, "no .partial file may remain")
    }

    func testAdoptFileOutsideLibraryDoesNotCreateSource() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-adopt-ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shot = folder.appendingPathComponent("shot.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: shot)

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-adopt-ext-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let asset = try await library.adoptFile(at: shot)
        XCTAssertEqual(asset.displayName, "shot.jpg")
        let sources = await library.snapshot().sources
        XCTAssertTrue(sources.isEmpty, "Opening an external file must not add a sidebar source")
    }

    func testWebDAVXMLParser() {
        let xml = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/remote.php/dav/files/user/Photos/</d:href>
            <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
          </d:response>
          <d:response>
            <d:href>/remote.php/dav/files/user/Photos/a.jpg</d:href>
            <d:propstat>
              <d:prop>
                <d:displayname>a.jpg</d:displayname>
                <d:getcontentlength>1234</d:getcontentlength>
                <d:resourcetype/>
              </d:prop>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.data(using: .utf8)!

        let entries = WebDAVXMLParser.parseDirectoryEntries(
            xml: xml,
            basePath: "/remote.php/dav/files/user/Photos/",
            relativeRoot: ""
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].name, "a.jpg")
        XCTAssertEqual(entries[0].isDirectory, false)
        XCTAssertEqual(entries[0].byteSize, 1234)
    }

    func testStillProbeAndSDRThumbnail() throws {
        let png = makeSolidPNG(width: 12, height: 8)
        let info = try XCTUnwrap(MediaImaging.probeImage(data: png))
        XCTAssertEqual(info.pixelWidth, 12)
        XCTAssertEqual(info.pixelHeight, 8)
        XCTAssertEqual(info.hdrKind, .sdr)

        let jpeg = try XCTUnwrap(MediaImaging.thumbnailJPEG(from: png, maxEdge: 6))
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        let thumb = try XCTUnwrap(MediaImaging.probeImage(data: jpeg))
        XCTAssertLessThanOrEqual(max(thumb.pixelWidth, thumb.pixelHeight), 6)
    }

    func testLocalScanRecordsImageSize() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-png-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = makeSolidPNG(width: 16, height: 10)
        try png.write(to: folder.appendingPathComponent("frame.png"))

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-png-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let source = try await library.addSource(name: "PNG", kind: .localFolder, rootURI: folder.path)
        try await library.connect(sourceId: source.id)
        _ = try await library.scan(sourceId: source.id)
        await library.processThumbnails()
        let assets = await library.snapshot(sourceId: source.id).assets
        let asset = try XCTUnwrap(assets.first)
        XCTAssertEqual(asset.width, 16)
        XCTAssertEqual(asset.height, 10)
        XCTAssertEqual(asset.hdrKind, .sdr)

        let thumbPath = await library.thumbPath(assetId: asset.id, variant: .grid)
        let thumb = try XCTUnwrap(thumbPath)
        XCTAssertTrue(thumb.hasSuffix(".jpg"))
    }

    func testBrowsingAFolderIndexesItsFiles() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-browse-\(UUID().uuidString)", isDirectory: true)
        let month = folder.appendingPathComponent("2025/06", isDirectory: true)
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: month.appendingPathComponent("IMG_0542.HEIC"))
        try Data("clip".utf8).write(to: month.appendingPathComponent("IMG_0542.MOV"))
        try Data("note".utf8).write(to: month.appendingPathComponent("readme.txt"))

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-browse-idx-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let source = try await library.addSource(name: "Family", kind: .localFolder, rootURI: folder.path)
        let entries = try await library.listDirectory(sourceId: source.id, path: "2025/06")
        let added = try await library.importListedMedia(sourceId: source.id, entries: entries)
        XCTAssertEqual(added, 2)

        let assets = await library.snapshot(sourceId: source.id, pathPrefix: "2025/06").assets
        XCTAssertEqual(Set(assets.map(\.relativePath)), ["2025/06/IMG_0542.HEIC", "2025/06/IMG_0542.MOV"])
        let again = try await library.importListedMedia(sourceId: source.id, entries: entries)
        XCTAssertEqual(again, 0)
    }

    func testFolderAndKindFilters() async throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediashelf-filter-\(UUID().uuidString)", isDirectory: true)
        let library = LibraryService(supportDirectory: support)
        try await library.bootstrap()
        let source = try await library.addSource(name: "Filter", kind: .localFolder, rootURI: "/tmp/mediashelf-filter")

        func asset(path: String, kind: MediaKind) -> MediaAsset {
            MediaAsset(
                sourceId: source.id,
                relativePath: path,
                displayName: (path as NSString).lastPathComponent,
                kind: kind,
                byteSize: 1,
                modifiedAt: Date()
            )
        }
        await library.index.upsertAsset(asset(path: "trip/a.jpg", kind: .image))
        await library.index.upsertAsset(asset(path: "trip/clip.mp4", kind: .video))
        await library.index.upsertAsset(asset(path: "trip/day/nested.jpg", kind: .image))
        await library.index.upsertAsset(asset(path: "other/c.jpg", kind: .image))

        let trip = await library.snapshot(sourceId: source.id, pathPrefix: "trip").assets
        XCTAssertEqual(Set(trip.map(\.relativePath)), ["trip/a.jpg", "trip/clip.mp4", "trip/day/nested.jpg"])

        let photos = await library.snapshot(sourceId: source.id, kind: .image, pathPrefix: "trip").assets
        XCTAssertEqual(Set(photos.map(\.relativePath)), ["trip/a.jpg", "trip/day/nested.jpg"])

        let day = await library.snapshot(sourceId: source.id, pathPrefix: "trip/day").assets
        XCTAssertEqual(day.map(\.relativePath), ["trip/day/nested.jpg"])

        let folders = await library.folderPaths(sourceId: source.id)
        XCTAssertEqual(folders, ["other", "trip", "trip/day"])
    }

    func testPhotoGesturesPageZoomAndDismiss() {
        var state = PhotoGestureState()
        XCTAssertEqual(state.pinchChanged(magnification: 2, anchor: .zero, in: .zero), nil)
        state.pinchEnded()
        XCTAssertEqual(state.scale, 2, accuracy: 0.001)

        var zoomed = PhotoGestureState()
        _ = zoomed.pinchChanged(magnification: 8, anchor: .zero, in: .zero)
        XCTAssertEqual(zoomed.scale, PhotoGestureState.maximumScale, accuracy: 0.001)

        var tap = PhotoGestureState()
        XCTAssertEqual(tap.doubleTap(at: CGPoint(x: 10, y: 10), in: CGSize(width: 100, height: 100)), .zoom)
        XCTAssertEqual(tap.scale, PhotoGestureState.doubleTapScale, accuracy: 0.001)
        _ = tap.doubleTap(at: .zero, in: .zero)
        XCTAssertEqual(tap.scale, 1, accuracy: 0.001)

        var paging = PhotoGestureState()
        paging.dragChanged(translation: CGSize(width: -120, height: 4))
        XCTAssertEqual(paging.dragEnded(translation: CGSize(width: -120, height: 4), velocity: .zero), .page(1))

        var dismissing = PhotoGestureState()
        dismissing.dragChanged(translation: CGSize(width: 2, height: 160))
        XCTAssertEqual(dismissing.dragEnded(translation: CGSize(width: 2, height: 160), velocity: .zero), .dismiss)

        var tilt = PhotoGestureState()
        tilt.rotateChanged(degrees: 12)
        XCTAssertEqual(tilt.rotationDegrees, 12)
        tilt.rotateEnded()
        XCTAssertEqual(tilt.rotationDegrees, 0)

        XCTAssertEqual(PhotoGestureState.skipSeconds(atX: 10, width: 300), -10)
        XCTAssertEqual(PhotoGestureState.skipSeconds(atX: 280, width: 300), 10)
        XCTAssertNil(PhotoGestureState.skipSeconds(atX: 150, width: 300))
    }

    private func makeSolidPNG(width: Int, height: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: MoveProgress?

    func record(_ progress: MoveProgress) {
        lock.lock()
        latest = progress
        lock.unlock()
    }

    var last: MoveProgress? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }
}

/// Counts how often the thumbnail pass asks a source for a local file URL.
private actor CountingSource: MediaSource {
    nonisolated let config: MediaSourceConfig
    private(set) var localLookups = 0

    init(config: MediaSourceConfig) {
        self.config = config
    }

    var connectionState: ConnectionState { get async { .online } }
    func connect() async throws {}
    func disconnect() async {}
    func listDirectory(at relativePath: String) async throws -> [DirectoryEntry] { [] }
    func readData(at relativePath: String, maxBytes: Int?) async throws -> Data { Data() }

    func localFileURL(at relativePath: String) async -> URL? {
        localLookups += 1
        return URL(fileURLWithPath: "/tmp/\(relativePath)")
    }
}
