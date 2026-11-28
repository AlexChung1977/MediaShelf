import Foundation

/// Reads containers AVFoundation cannot open (MKV, WebM, AVI) through a local ffmpeg install.
enum FFmpegFrames {
    #if os(macOS)
    static func posterJPEG(url: URL, maxEdge: Int) -> Data? {
        guard let ffmpeg = tool("ffmpeg") else { return nil }
        let duration = durationSeconds(url: url)
        let edge = max(1, maxEdge)
        var fallback: Data?
        for seconds in posterTimes(duration: duration) {
            let data = output(ffmpeg, arguments: [
                "-hide_banner", "-loglevel", "error", "-nostdin",
                "-ss", String(format: "%.2f", seconds),
                "-i", url.path,
                "-frames:v", "1", "-an", "-sn", "-dn",
                "-vf", "scale=\(edge):\(edge):force_original_aspect_ratio=decrease,format=yuvj420p",
                "-q:v", "4",
                "-f", "image2pipe", "-c:v", "mjpeg", "-"
            ])
            guard let data, data.starts(with: [0xFF, 0xD8]) else { continue }
            if MediaImaging.posterJPEGIsMostlyBlank(data) {
                if fallback == nil { fallback = data }
                continue
            }
            return data
        }
        return fallback
    }

    static func durationSeconds(url: URL) -> Double? {
        guard let ffprobe = tool("ffprobe"),
              let data = output(ffprobe, arguments: [
                "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", url.path
              ]),
              let text = String(data: data, encoding: .utf8),
              let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite, value > 0
        else { return nil }
        return value
    }

    private static func posterTimes(duration: Double?) -> [Double] {
        guard let duration, duration > 0.5 else { return [0] }
        let end = max(duration - 0.1, 0)
        return [
            min(max(duration * 0.25, 0.5), end),
            min(1, end),
            min(duration * 0.1, end),
            min(3, end),
            min(duration * 0.5, end),
            0,
        ]
    }

    private static func tool(_ name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".homebrew/bin/\(name)"),
            URL(fileURLWithPath: "/opt/homebrew/bin/\(name)"),
            URL(fileURLWithPath: "/usr/local/bin/\(name)")
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func output(_ tool: URL, arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle(forWritingAtPath: "/dev/null") ?? FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, data.isEmpty == false else { return nil }
        return data
    }
    #else
    static func posterJPEG(url: URL, maxEdge: Int) -> Data? { nil }
    static func durationSeconds(url: URL) -> Double? { nil }
    #endif
}
