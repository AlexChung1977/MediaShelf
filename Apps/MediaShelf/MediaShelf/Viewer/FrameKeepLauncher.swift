import Foundation

#if os(macOS)
import AppKit
import UniformTypeIdentifiers

/// Hands a video file to the user's chosen editing app (FrameKeep by default).
enum EditorLauncher {
    /// UserDefaults key holding a custom `.app` path. Empty means FrameKeep.
    static let customAppPathKey = "editorAppPath"
    private static let frameKeepBundleIdentifier = "app.framekeep.Framekeep"

    static var customAppPath: String {
        UserDefaults.standard.string(forKey: customAppPathKey) ?? ""
    }

    static var isUsingCustomApp: Bool {
        customAppPath.isEmpty == false
    }

    /// Display name for the current target, e.g. "FrameKeep" or "Final Cut Pro".
    static var appName: String {
        guard let url = applicationURL() else {
            return isUsingCustomApp
                ? URL(fileURLWithPath: customAppPath).deletingPathExtension().lastPathComponent
                : "FrameKeep"
        }
        return displayName(of: url)
    }

    static var isInstalled: Bool { applicationURL() != nil }

    static func displayName(of app: URL) -> String {
        if let bundle = Bundle(url: app) {
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, name.isEmpty == false {
                return name
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, name.isEmpty == false {
                return name
            }
        }
        return app.deletingPathExtension().lastPathComponent
    }

    /// Opens `file` in `app` (default: the configured editor). Returns the running editor, or nil on failure.
    @discardableResult
    static func open(_ file: URL, with app: URL? = nil) async -> NSRunningApplication? {
        guard let app = app ?? applicationURL() else { return nil }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration) { running, error in
                continuation.resume(returning: error == nil ? running : nil)
            }
        }
    }

    /// Remembers `app` as the editor; nil goes back to FrameKeep.
    static func setApp(_ app: URL?) {
        if let app {
            UserDefaults.standard.set(app.path, forKey: customAppPathKey)
        } else {
            UserDefaults.standard.removeObject(forKey: customAppPathKey)
        }
    }

    /// Apps macOS says can open files with `pathExtension`, current editor first, without MediaShelf itself.
    static func candidateApps(forExtension pathExtension: String) -> [URL] {
        let type = UTType(filenameExtension: pathExtension) ?? .movie
        let current = applicationURL()?.standardizedFileURL
        var seen = Set<String>()
        var apps: [URL] = []
        for app in NSWorkspace.shared.urlsForApplications(toOpen: type) {
            let id = Bundle(url: app)?.bundleIdentifier ?? app.path
            guard id != Bundle.main.bundleIdentifier, seen.insert(id).inserted else { continue }
            apps.append(app)
        }
        apps.sort { lhs, rhs in
            if lhs.standardizedFileURL == current { return true }
            if rhs.standardizedFileURL == current { return false }
            return displayName(of: lhs).localizedStandardCompare(displayName(of: rhs)) == .orderedAscending
        }
        if let current, apps.contains(where: { $0.standardizedFileURL == current }) == false {
            apps.insert(current, at: 0)
        }
        return apps
    }

    static func isCurrent(_ app: URL) -> Bool {
        applicationURL()?.standardizedFileURL == app.standardizedFileURL
    }

    /// Lets the user pick any `.app`; returns nil if cancelled.
    @MainActor
    static func pickApp() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "選擇"
        panel.message = "選擇要用來剪接影片的軟體"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private static func applicationURL() -> URL? {
        let custom = customAppPath
        if custom.isEmpty == false {
            let url = URL(fileURLWithPath: custom)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        // Two debug builds share this bundle id. Opening "whichever Launch Services
        // picks" starts a second copy while the already-running one swallows the file.
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: frameKeepBundleIdentifier).first,
           let url = running.bundleURL,
           FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        if let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: frameKeepBundleIdentifier) {
            return registered
        }
        let home = NSHomeDirectory()
        let candidates = [
            "/Applications/Framekeep.app",
            "\(home)/Applications/Framekeep.app",
            "\(home)/app_source/FrameKeep/.derivedData/Build/Products/Debug/Framekeep.app",
        ]
        return candidates
            .map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
#endif
