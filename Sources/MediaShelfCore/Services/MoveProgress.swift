import Foundation

/// Snapshot of a running file move, measured in bytes rather than file count.
public struct MoveProgress: Sendable, Equatable {
    /// Files fully moved so far.
    public var completedFiles: Int
    public var totalFiles: Int
    /// Name of the file currently being copied.
    public var currentFileName: String
    public var bytesDone: Int64
    public var bytesTotal: Int64
    /// Smoothed transfer speed, bytes per second. Zero until enough data arrives.
    public var bytesPerSecond: Double
    /// Seconds left at the current speed, or nil when it cannot be estimated yet.
    public var secondsRemaining: Double?
    public var isFinished: Bool

    /// 0...1 by bytes. Falls back to file count when every file is empty.
    public var fraction: Double {
        if bytesTotal > 0 {
            return min(max(Double(bytesDone) / Double(bytesTotal), 0), 1)
        }
        guard totalFiles > 0 else { return 0 }
        return Double(completedFiles) / Double(totalFiles)
    }
}

/// Turns raw byte callbacks into throttled, speed-smoothed `MoveProgress` updates.
final class MoveProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private let totalFiles: Int
    private let totalBytes: Int64
    private let sink: (@Sendable (MoveProgress) -> Void)?

    private var startedAt = Date()
    private var completedFiles = 0
    private var currentName = ""
    private var bytesBeforeFile: Int64 = 0
    private var copiedInFile: Int64 = 0
    private var lastEmitAt = Date.distantPast
    private var lastEmitBytes: Int64 = 0
    private var smoothedSpeed: Double = 0

    init(totalFiles: Int, totalBytes: Int64, sink: (@Sendable (MoveProgress) -> Void)?) {
        self.totalFiles = totalFiles
        self.totalBytes = totalBytes
        self.sink = sink
    }

    func start() {
        lock.lock()
        startedAt = Date()
        lastEmitAt = .distantPast
        lastEmitBytes = 0
        lock.unlock()
        emit(force: true, finished: false)
    }

    func beginFile(index: Int, name: String, bytesBefore: Int64) {
        lock.lock()
        completedFiles = index
        currentName = name
        bytesBeforeFile = bytesBefore
        copiedInFile = 0
        lock.unlock()
        emit(force: true, finished: false)
    }

    func update(copiedInFile copied: Int64) {
        lock.lock()
        copiedInFile = copied
        lock.unlock()
        emit(force: false, finished: false)
    }

    func endFile(index: Int, bytesAfter: Int64) {
        lock.lock()
        completedFiles = index + 1
        bytesBeforeFile = bytesAfter
        copiedInFile = 0
        lock.unlock()
        emit(force: true, finished: false)
    }

    func finish() {
        emit(force: true, finished: true)
    }

    private func emit(force: Bool, finished: Bool) {
        guard let sink else { return }
        lock.lock()
        let now = Date()
        let done = bytesBeforeFile + copiedInFile
        if force == false, now.timeIntervalSince(lastEmitAt) < 0.2 {
            lock.unlock()
            return
        }
        let elapsed = now.timeIntervalSince(lastEmitAt)
        if lastEmitAt != .distantPast, elapsed > 0.05, done >= lastEmitBytes {
            let instant = Double(done - lastEmitBytes) / elapsed
            smoothedSpeed = smoothedSpeed == 0 ? instant : smoothedSpeed * 0.7 + instant * 0.3
        }
        lastEmitAt = now
        lastEmitBytes = done
        let remainingBytes = max(totalBytes - done, 0)
        let eta: Double? = (smoothedSpeed > 1 && remainingBytes > 0)
            ? Double(remainingBytes) / smoothedSpeed
            : nil
        let progress = MoveProgress(
            completedFiles: completedFiles,
            totalFiles: totalFiles,
            currentFileName: currentName,
            bytesDone: done,
            bytesTotal: totalBytes,
            bytesPerSecond: smoothedSpeed,
            secondsRemaining: eta,
            isFinished: finished
        )
        lock.unlock()
        sink(progress)
    }
}
