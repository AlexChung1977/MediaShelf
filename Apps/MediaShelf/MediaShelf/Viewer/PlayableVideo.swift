import AVFoundation
import CryptoKit
import Foundation
import VideoToolbox

struct PlayableFile: Sendable {
    var url: URL
    var totalSeconds: Double?
    var segmentDirectory: URL?
}

#if os(iOS)
/// iOS cannot launch ffmpeg, so only containers AVFoundation opens directly will play.
actor PlayableVideo {
    enum Result: Sendable {
        case ready(PlayableFile)
        case external(URL, String)
        case failed(String)
    }

    static let shared = PlayableVideo()
    static let vp9HardwareDecode = false

    func prepare(_ url: URL, status: @escaping @Sendable (String) -> Void) async -> Result {
        let file = PlayableFile(url: url, totalSeconds: nil, segmentDirectory: nil)
        let asset = AVURLAsset(url: url)
        if (try? await asset.load(.isPlayable)) ?? false { return .ready(file) }
        return .failed("iPhone 目前無法播放這個格式。")
    }
}
#else
/// MKV and WebM are containers. Bitstreams VideoToolbox can decode are copied into an MP4.
/// Anything else is handed to OmniPlayer.
actor PlayableVideo {
    enum Result: Sendable {
        case ready(PlayableFile)
        case external(URL, String)
        case failed(String)
    }

    static let shared = PlayableVideo()

    /// The VP9 hardware decoder ships with macOS but stays hidden from AVFoundation
    /// until the process registers it.
    static let vp9HardwareDecode: Bool = {
        #if os(macOS)
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
        #else
        return false
        #endif
    }()

    /// Containers AVFoundation often cannot open directly.
    private static let containers: Set<String> = ["mkv", "mk3d", "mks", "webm", "avi"]
    /// Extensions we still try natively first (MOV/MP4), then remux if needed.
    private static let nativeFirst: Set<String> = ["mov", "mp4", "m4v", "mts", "m2ts", "mpg", "mpeg"]
    private static let baseVideoCopy: Set<String> = [
        "h264", "hevc", "av1", "mpeg4", "mpeg2video", "prores", "h263", "mjpeg", "dnxhd", "dnxhr",
    ]
    private static var videoCopy: Set<String> {
        vp9HardwareDecode ? baseVideoCopy.union(["vp9"]) : baseVideoCopy
    }
    private static let audioCopy: Set<String> = ["aac", "ac3", "eac3", "mp3", "alac", "opus", "flac", "pcm_s16le", "pcm_s24le"]

    private var jobs: [String: EncodeSession] = [:]

    static func needsPreparation(_ url: URL) -> Bool {
        containers.contains(url.pathExtension.lowercased())
    }

    func prepare(_ url: URL, status: @escaping @Sendable (String) -> Void) async -> Result {
        let file = PlayableFile(url: url, totalSeconds: nil, segmentDirectory: nil)
        let ext = url.pathExtension.lowercased()
        if Self.containers.contains(ext) == false {
            if await Self.nativePlayable(url) {
                return .ready(file)
            }
            // MOV and some MP4s claim a track but AVFoundation still cannot play them.
            guard Self.nativeFirst.contains(ext) else {
                return .external(url, "這個格式")
            }
            status("正在準備 \(ext.uppercased())…")
        }

        let directory = Self.cacheDirectory(for: url)
        let movie = directory.appendingPathComponent("movie.mp4")
        if await Self.nativePlayable(movie) {
            return .ready(PlayableFile(url: movie, totalSeconds: Self.readDuration(in: directory), segmentDirectory: nil))
        }
        let first = directory.appendingPathComponent("seg-0000.mp4")
        let done = directory.appendingPathComponent("done")
        if FileManager.default.fileExists(atPath: done.path), await Self.nativePlayable(first) {
            return .ready(PlayableFile(url: first, totalSeconds: Self.readDuration(in: directory), segmentDirectory: directory))
        }

        let key = Self.cacheKey(for: url)
        if let existing = jobs[key] { return await existing.gate.wait() }

        // The NAS link is slow; an unfinished copy of the previous video would starve this one.
        for (other, session) in jobs where other != key {
            session.cancel()
        }
        let session = EncodeSession()
        let task = Task.detached {
            await Self.produce(url, directory: directory, status: status, session: session)
        }
        jobs[key] = session
        Task { await self.clear(key: key, session: session, task: task) }
        return await session.gate.wait()
    }

    private func clear(key: String, session: EncodeSession, task: Task<Void, Never>) async {
        await task.value
        if jobs[key] === session { jobs[key] = nil }
    }

    private static func produce(
        _ url: URL,
        directory: URL,
        status: @escaping @Sendable (String) -> Void,
        session: EncodeSession
    ) async {
        let gate = session.gate
        guard let ffmpeg = ffmpegURL() else {
            gate.publish(.external(url, "這個格式"))
            return
        }
        let probe = ffmpeg.deletingLastPathComponent().appendingPathComponent("ffprobe")
        guard FileManager.default.isExecutableFile(atPath: probe.path) else {
            gate.publish(.external(url, "這個格式"))
            return
        }
        guard let video = codec(tool: probe, url: url, stream: "v:0") else {
            gate.publish(.failed("這部影片沒有影像軌。"))
            return
        }
        if videoCopy.contains(video) {
            await copySegments(url, video: video, ffmpeg: ffmpeg, probe: probe, directory: directory, status: status, session: session)
        } else {
            gate.publish(.external(url, Self.label(video)))
        }
    }

    /// Copies the original bitstream into short MP4 segments so playback starts after the
    /// first few seconds arrive from the NAS instead of after the whole file.
    private static func copySegments(
        _ url: URL,
        video: String,
        ffmpeg: URL,
        probe: URL,
        directory: URL,
        status: @escaping @Sendable (String) -> Void,
        session: EncodeSession
    ) async {
        let gate = session.gate
        let audio = codec(tool: probe, url: url, stream: "a:0")
        let copyAudio = audio.map { audioCopy.contains($0) } ?? true
        let duration = mediaDuration(tool: probe, url: url) ?? 0
        if duration > 0 {
            try? String(duration).write(to: directory.appendingPathComponent("duration.txt"), atomically: true, encoding: .utf8)
        }
        let label = url.pathExtension.uppercased()
        status("正在準備 \(label.isEmpty ? "影片" : label)…")
        cleanSegments(in: directory)

        var arguments = [
            "-hide_banner", "-loglevel", "error", "-nostats", "-y",
            "-i", url.path,
            "-map", "0:v:0"
        ]
        if audio != nil { arguments += ["-map", "0:a:0?"] }
        arguments += ["-c:v", "copy"]
        if video == "hevc" { arguments += ["-tag:v", "hvc1"] }
        if audio != nil {
            arguments += ["-c:a", copyAudio ? "copy" : "aac"]
            if copyAudio == false { arguments += ["-b:a", "256k"] }
        }
        arguments += [
            "-f", "segment",
            "-segment_time", "4",
            "-segment_format", "mp4",
            "-reset_timestamps", "1",
            directory.appendingPathComponent("seg-%04d.mp4").path
        ]

        guard let process = start(ffmpeg, arguments: arguments, log: directory.appendingPathComponent("encode.log")) else {
            gate.publish(.failed("無法開啟這部影片。"))
            return
        }
        session.attach(process)

        var published = false
        while true {
            if session.isCancelled {
                process.terminate()
                break
            }
            let first = directory.appendingPathComponent("seg-0000.mp4")
            let size = (try? first.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            // Start as soon as the first segment is playable; later segments keep filling in.
            if published == false, size > 40_000 || (size > 10_000 && process.isRunning == false) {
                if await nativePlayable(first) {
                    gate.publish(.ready(PlayableFile(
                        url: first,
                        totalSeconds: duration > 0 ? duration : nil,
                        segmentDirectory: directory
                    )))
                    published = true
                } else if process.isRunning == false {
                    break
                }
            }
            if process.isRunning == false { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        process.waitUntilExit()
        if session.isCancelled {
            cleanSegments(in: directory)
            gate.publish(.failed("已改播其他影片。"))
            return
        }
        guard published else {
            gate.publish(.failed("無法開啟這部影片。"))
            return
        }
        FileManager.default.createFile(atPath: directory.appendingPathComponent("done").path, contents: Data())
        if process.terminationStatus == 0 {
            concat(directory: directory, ffmpeg: ffmpeg)
        }
    }

    private static func concat(directory: URL, ffmpeg: URL) {
        let names = segmentNames(in: directory)
        guard names.isEmpty == false else { return }
        let list = names.map { "file '\($0.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: "\n")
        let listURL = directory.appendingPathComponent("list.txt")
        try? list.write(to: listURL, atomically: true, encoding: .utf8)
        let partial = directory.appendingPathComponent("movie.part.mp4")
        let movie = directory.appendingPathComponent("movie.mp4")
        try? FileManager.default.removeItem(at: partial)
        let process = Process()
        process.executableURL = ffmpeg
        process.currentDirectoryURL = directory
        process.arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-f", "concat", "-safe", "0", "-i", "list.txt",
            "-c", "copy", "-movflags", "+faststart", "movie.part.mp4"
        ]
        process.standardOutput = freshNull()
        process.standardError = freshNull()
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: partial)
            return
        }
        try? FileManager.default.removeItem(at: movie)
        try? FileManager.default.moveItem(at: partial, to: movie)
    }

    private static func cleanSegments(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("seg-") || name == "done" || name == "progress.txt" || name == "encode.log" {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static func segmentNames(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("seg-") && $0.hasSuffix(".mp4") }.sorted()
    }

    private static func nativePlayable(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let asset = AVURLAsset(url: url)
        return (try? await asset.load(.isPlayable)) ?? false
    }

    private static func codec(tool: URL, url: URL, stream: String) -> String? {
        codecField(tool: tool, url: url, field: "codec_name", stream: stream)
    }

    private static func codecField(tool: URL, url: URL, field: String, stream: String = "v:0") -> String? {
        let text = probeText(tool: tool, arguments: [
            "-v", "error", "-select_streams", stream,
            "-show_entries", "stream=\(field)",
            "-of", "csv=p=0", url.path
        ])
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.isEmpty ? nil : name
    }

    private static func mediaDuration(tool: URL, url: URL) -> Double? {
        let text = probeText(tool: tool, arguments: [
            "-v", "error", "-show_entries", "format=duration",
            "-of", "csv=p=0", url.path
        ])
        return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func readDuration(in directory: URL) -> Double? {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("duration.txt"), encoding: .utf8) else { return nil }
        let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        return (value ?? 0) > 0 ? value : nil
    }

    private static func probeText(tool: URL, arguments: [String]) -> String {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try? FileHandle(forWritingTo: log)
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = freshNull()
        do { try process.run() } catch { return "" }
        process.waitUntilExit()
        try? handle?.close()
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: log)
        return text
    }

    private static func start(_ tool: URL, arguments: [String], log: URL?) -> Process? {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = freshNull()
        if let log {
            FileManager.default.createFile(atPath: log.path, contents: nil)
            process.standardError = (try? FileHandle(forWritingTo: log)) ?? freshNull()
        } else {
            process.standardError = freshNull()
        }
        do { try process.run() } catch { return nil }
        return process
    }

    private static func freshNull() -> FileHandle {
        FileHandle(forWritingAtPath: "/dev/null") ?? FileHandle.nullDevice
    }

    private static func ffmpegURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".homebrew/bin/ffmpeg"),
            URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
            URL(fileURLWithPath: "/usr/local/bin/ffmpeg")
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func cacheDirectory(for url: URL) -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaShelf/playback", isDirectory: true)
            .appendingPathComponent(cacheKey(for: url), isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func cacheKey(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let stamp = "\(values?.fileSize ?? 0)-\(Int(values?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
        let digest = SHA256.hash(data: Data(url.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex)-\(stamp)"
    }

    private static func label(_ codec: String) -> String {
        switch codec {
        case "h264": return "H.264"
        case "hevc": return "HEVC"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "vp8": return "VP8"
        case "mpeg4": return "MPEG-4"
        case "mpeg2video": return "MPEG-2"
        case "prores": return "ProRes"
        default: return codec.uppercased()
        }
    }
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var result: PlayableVideo.Result?
    private var waiters: [CheckedContinuation<PlayableVideo.Result, Never>] = []

    func publish(_ value: PlayableVideo.Result) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = value
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume(returning: value) }
    }

    func wait() async -> PlayableVideo.Result {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}

private final class EncodeSession: @unchecked Sendable {
    let gate = Gate()
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let stop = cancelled
        lock.unlock()
        if stop { process.terminate() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if running?.isRunning == true { running?.terminate() }
    }
}
#endif
