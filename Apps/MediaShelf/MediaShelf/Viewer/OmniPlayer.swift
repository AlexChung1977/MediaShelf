import Foundation

#if os(macOS)
import AppKit

enum OmniPlayer {
    static func open(_ file: URL) async -> Bool {
        guard let app = applicationURL() else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration) { _, error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    private static func applicationURL() -> URL? {
        if let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mac.utility.media.player") {
            return registered
        }
        let candidates = [
            URL(fileURLWithPath: "/Applications/OmniPlayerStore.app"),
            URL(fileURLWithPath: "/Applications/OmniPlayer.app")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
#endif
