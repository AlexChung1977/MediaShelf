#if os(macOS)
import AppKit
import Foundation
import Network

/// Ensures `/Volumes/<share>` paths used by library sources are mounted.
/// Prefers share→host hints, then UserDefaults `smbMountHosts`, then Bonjour `_smb._tcp`.
actor NASVolumeMount {
    static let shared = NASVolumeMount()
    /// A share that failed to mount is left alone for this long unless the user explicitly asks.
    static let retryInterval: TimeInterval = 600
    private var failedAt: [String: Date] = [:]
    private var mountsInFlight: Set<String> = []

    /// `force` is for explicit user actions (the 連線 button). Background callers respect the retry
    /// interval, and only `force` may fall back to opening the share in Finder, which can pop up
    /// an authentication dialog.
    func ensureMounted(rootPath: String, force: Bool = false) async -> Bool {
        let path = Self.filePath(rootPath)
        if FileManager.default.fileExists(atPath: path) { return true }
        guard path.hasPrefix("/Volumes/") else { return false }
        let pieces = path.split(separator: "/").map(String.init)
        guard pieces.count >= 2, pieces[0] == "Volumes" else { return false }
        let share = pieces[1]
        let volume = "/Volumes/\(share)"
        if FileManager.default.fileExists(atPath: volume) {
            return FileManager.default.fileExists(atPath: path)
        }
        if force == false, let failed = failedAt[volume],
           Date().timeIntervalSince(failed) < Self.retryInterval {
            return false
        }
        // Actor reentrancy: don't let two callers mount the same share at once.
        guard mountsInFlight.contains(volume) == false else {
            return FileManager.default.fileExists(atPath: path)
        }
        mountsInFlight.insert(volume)
        defer { mountsInFlight.remove(volume) }

        var hosts = Self.hosts(forShare: share)
        let discovered = await Self.discoverSMBHosts()
        for host in discovered where hosts.contains(where: { $0.caseInsensitiveCompare(host) == .orderedSame }) == false {
            hosts.append(host)
        }

        var mounted = false
        for host in hosts {
            if await Self.mount(host: host, share: share, allowFinderFallback: force) {
                if FileManager.default.fileExists(atPath: path) || FileManager.default.fileExists(atPath: volume) {
                    mounted = true
                    break
                }
            }
            if FileManager.default.fileExists(atPath: volume) {
                mounted = true
                break
            }
        }

        if mounted {
            failedAt[volume] = nil
        } else {
            failedAt[volume] = Date()
        }
        return FileManager.default.fileExists(atPath: path)
            || (mounted && FileManager.default.fileExists(atPath: volume))
    }

    /// Mount every distinct `/Volumes/<share>` referenced by the given roots.
    func ensureMounted(roots: [String], force: Bool = false) async -> [String: Bool] {
        var uniqueShares: [String: String] = [:]
        for root in roots {
            let path = Self.filePath(root)
            guard path.hasPrefix("/Volumes/") else { continue }
            let pieces = path.split(separator: "/").map(String.init)
            guard pieces.count >= 2 else { continue }
            let share = pieces[1]
            uniqueShares[share] = "/Volumes/\(share)"
        }
        var results: [String: Bool] = [:]
        for (share, volume) in uniqueShares.sorted(by: { $0.key < $1.key }) {
            results[share] = await ensureMounted(rootPath: volume, force: force)
        }
        return results
    }

    private static func filePath(_ root: String) -> String {
        if root.hasPrefix("file:") {
            return URL(string: root)?.path ?? root
        }
        return root
    }

    /// Hosts to try for a given share name, most specific first.
    private static func hosts(forShare share: String) -> [String] {
        var hosts: [String] = []
        for host in shareHostHints()[share] ?? [] {
            appendUnique(&hosts, host)
        }
        for host in configuredHosts() {
            appendUnique(&hosts, host)
        }
        return hosts
    }

    /// Known share → SMB host. Override with UserDefaults `smbShareHosts` JSON:
    /// `{"PN40-W11-D":["alex-pn40-w11.local"],"home":["Alex-NAS.local"]}`
    private static func shareHostHints() -> [String: [String]] {
        var hints: [String: [String]] = [
            "PN40-W11-D": ["alex-pn40-w11.local", "alex-pn40-w11"],
            "home": ["Alex-NAS.local", "Alex-NAS"],
            "video": ["Alex-NAS.local", "Alex-NAS"],
        ]
        if let data = UserDefaults.standard.data(forKey: "smbShareHosts"),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            for (share, hosts) in decoded {
                hints[share] = hosts
            }
        } else if let raw = UserDefaults.standard.dictionary(forKey: "smbShareHosts") as? [String: [String]] {
            for (share, hosts) in raw {
                hints[share] = hosts
            }
        }
        return hints
    }

    /// Comma-separated hosts, e.g. `Alex-NAS.local,alex-pn40-w11.local`.
    private static func configuredHosts() -> [String] {
        let raw = UserDefaults.standard.string(forKey: "smbMountHosts")
            ?? "Alex-NAS.local,alex-pn40-w11.local"
        return raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
    }

    private static func appendUnique(_ hosts: inout [String], _ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return }
        if hosts.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return }
        hosts.append(trimmed)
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
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.5) {
                gate.resume {
                    browser.cancel()
                    continuation.resume(returning: [])
                }
            }
        }
    }

    private static func mount(host: String, share: String, allowFinderFallback: Bool) async -> Bool {
        let encodedShare = share.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? share
        let target = "smb://\(host)/\(encodedShare)"
        let volume = "/Volumes/\(share)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "mount volume \"\(target)\""]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        for _ in 0..<40 {
            if process.isRunning == false { break }
            if FileManager.default.fileExists(atPath: volume) {
                if process.isRunning { process.terminate() }
                return true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if process.isRunning { process.terminate() }
        if FileManager.default.fileExists(atPath: volume) { return true }
        // Finder may show a password prompt, so only an explicit user action gets this fallback.
        guard allowFinderFallback, let url = URL(string: target) else { return false }
        _ = await MainActor.run { NSWorkspace.shared.open(url) }
        for _ in 0..<40 where FileManager.default.fileExists(atPath: volume) == false {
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
