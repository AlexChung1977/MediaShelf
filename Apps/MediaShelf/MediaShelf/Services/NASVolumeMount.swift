#if os(macOS)
import AppKit
import Foundation
import Network

/// Mounts an SMB volume when a library folder lives under `/Volumes/<share>` and that disk is absent.
actor NASVolumeMount {
    static let shared = NASVolumeMount()
    private var attempted: Set<String> = []

    func ensureMounted(rootPath: String) async -> Bool {
        let path = Self.filePath(rootPath)
        if FileManager.default.fileExists(atPath: path) { return true }
        guard path.hasPrefix("/Volumes/") else { return false }
        let pieces = path.split(separator: "/").map(String.init)
        guard pieces.count >= 2, pieces[0] == "Volumes" else { return false }
        let share = pieces[1]
        let volume = "/Volumes/\(share)"
        if FileManager.default.fileExists(atPath: volume) { return FileManager.default.fileExists(atPath: path) }
        if attempted.contains(volume) { return FileManager.default.fileExists(atPath: path) }
        attempted.insert(volume)

        let hosts = await Self.discoverSMBHosts()
        for host in hosts {
            if await Self.mount(host: host, share: share), FileManager.default.fileExists(atPath: path) {
                return true
            }
        }
        return FileManager.default.fileExists(atPath: path)
    }

    private static func filePath(_ root: String) -> String {
        if root.hasPrefix("file:") {
            return URL(string: root)?.path ?? root
        }
        return root
    }

    private static func discoverSMBHosts() async -> [String] {
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: "local."), using: .tcp)
        let gate = ResumeOnce()
        return await withCheckedContinuation { continuation in
            browser.browseResultsChangedHandler = { results, _ in
                let hosts = results.compactMap { result -> String? in
                    guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.isEmpty == false else { return nil }
                    return trimmed.contains(".") ? trimmed : "\(trimmed).local"
                }
                guard hosts.isEmpty == false else { return }
                gate.resume {
                    browser.cancel()
                    continuation.resume(returning: hosts)
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state {
                    gate.resume {
                        browser.cancel()
                        continuation.resume(returning: [])
                    }
                }
            }
            browser.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3) {
                gate.resume {
                    browser.cancel()
                    continuation.resume(returning: [])
                }
            }
        }
    }

    private static func mount(host: String, share: String) async -> Bool {
        let encodedShare = share.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? share
        let target = "smb://\(host)/\(encodedShare)"
        let volume = "/Volumes/\(share)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "mount volume \"\(target)\""]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        if FileManager.default.fileExists(atPath: volume) { return true }
        guard let url = URL(string: target) else { return false }
        _ = await MainActor.run { NSWorkspace.shared.open(url) }
        for _ in 0..<80 {
            if FileManager.default.fileExists(atPath: volume) { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return FileManager.default.fileExists(atPath: volume)
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func resume(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard done == false else { return }
        done = true
        body()
    }
}
#endif
