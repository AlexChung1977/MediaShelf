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
        XCTAssertEqual(MediaKindDetector.detect(fileName: "readme.txt"), .unknown)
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
        try await library.installDemoSources()

        let sources = await library.snapshot().sources
        guard let smb = sources.first(where: { $0.kind == .smb }) else {
            return XCTFail("missing demo SMB source")
        }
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
        let asset = try await library.adoptFile(at: shot)
        let names = await library.snapshot(sourceId: asset.sourceId).assets.map(\.displayName)
        XCTAssertEqual(names, ["shot.jpg"])
        let again = try await library.adoptFile(at: shot)
        XCTAssertEqual(again.id, asset.id)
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
