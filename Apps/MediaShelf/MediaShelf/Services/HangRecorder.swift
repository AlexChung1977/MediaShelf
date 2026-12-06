#if os(macOS)
import Foundation

/// Notices when the main thread stops responding and saves a `sample` of the app,
/// so a UI freeze leaves evidence instead of a guess.
///
/// Files go to `~/Library/Logs/MediaShelf/`: `hangs.log` has one line per freeze, and
/// `hang-<time>.txt` is the stack sample taken while it was frozen.
final class HangRecorder: @unchecked Sendable {
    static let shared = HangRecorder()

    private let lock = NSLock()
    private var lastBeat = Date()
    private var started = false
    private var lastSampleAt = Date.distantPast

    /// A freeze this long is worth recording.
    private let threshold: TimeInterval = 0.3
    /// `hangs.log` is appended from the watcher thread and from `note(_:)` callers.
    private let logQueue = DispatchQueue(label: "MediaShelf.HangRecorder.log")
    /// Don't sample again right after a sample, however many freezes happen.
    private let sampleCooldown: TimeInterval = 15

    private let directory: URL = FileManager.default
        .urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/MediaShelf", isDirectory: true)

    private init() {}

    /// Call on the main thread.
    func start() {
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard alreadyStarted == false else { return }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        note("launch pid=\(ProcessInfo.processInfo.processIdentifier) version=\(version)")

        // The main run loop proves it is alive by updating this timestamp.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.beat()
        }
        RunLoop.main.add(timer, forMode: .common)

        let thread = Thread { [weak self] in self?.watch() }
        thread.name = "MediaShelf.HangRecorder"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func beat() {
        lock.lock()
        lastBeat = Date()
        lock.unlock()
    }

    private func watch() {
        var stallStart: Date?
        var sampleName: String?
        while true {
            Thread.sleep(forTimeInterval: 0.2)
            lock.lock()
            let beat = lastBeat
            lock.unlock()

            if Date().timeIntervalSince(beat) > threshold {
                if stallStart == nil {
                    stallStart = beat
                    sampleName = sampleIfAllowed()
                }
            } else if let start = stallStart {
                let duration = beat.timeIntervalSince(start)
                note(String(format: "main thread stalled %.2fs", duration) + (sampleName.map { " (see \($0))" } ?? ""))
                stallStart = nil
                sampleName = nil
            }
        }
    }

    /// Runs `/usr/bin/sample` on ourselves. Returns the file name, or nil when skipped.
    private func sampleIfAllowed() -> String? {
        guard Date().timeIntervalSince(lastSampleAt) > sampleCooldown else { return nil }
        lastSampleAt = Date()
        let stamp = Self.fileStamp.string(from: Date())
        let name = "hang-\(stamp).txt"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), "3", "-file", directory.appendingPathComponent(name).path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return name
        } catch {
            return nil
        }
    }

    /// Appends one timestamped line to `hangs.log`. Safe from any thread.
    func note(_ message: String) {
        let now = Date()
        logQueue.async { [self] in
            log(message, at: now)
        }
    }

    /// Like `note(_:)`, but waits until the line is on disk. Use it right before the app exits.
    func noteNow(_ message: String) {
        let now = Date()
        logQueue.sync { [self] in
            log(message, at: now)
        }
    }

    private func log(_ message: String, at date: Date) {
        let line = "\(Self.logStamp.string(from: date)) \(message)\n"
        let url = directory.appendingPathComponent("hangs.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    private static let fileStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static let logStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
}
#endif
