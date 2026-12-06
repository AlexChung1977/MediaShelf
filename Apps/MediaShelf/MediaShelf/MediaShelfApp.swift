import SwiftUI
import MediaShelfCore
#if os(macOS)
import AppKit
import FramekeepKit
#endif

#if os(macOS)
@MainActor
final class FinderOpenBridge: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    static var queued: [URL] = []
    /// Finder / document open should show only the player, not the thumbnail library.
    static var preferPlayerOnly = false
    private static var suppressionWork: Task<Void, Never>?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        LibraryTopBarZoom.install()
        if Self.launchedToOpenDocuments || Self.hasFileArguments {
            Self.preferPlayerOnly = true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            if Self.preferPlayerOnly || Self.queued.isEmpty == false {
                Self.preferPlayerOnly = true
                Self.model?.standalonePlayerSession = true
                Self.hideLibraryWindows()
                Self.scheduleLibrarySuppression()
            } else {
                Self.ensureLibraryWindowIfNeeded()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Self.preferPlayerOnly || Self.model?.standalonePlayerSession == true {
            if let player = NSApp.windows.first(where: { Self.isPlayerWindow($0) }) {
                player.makeKeyAndOrderFront(nil)
            } else {
                NotificationCenter.default.post(name: .mediashelfOpenPlayerWindow, object: nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            return true
        }
        if flag == false {
            Self.ensureLibraryWindowIfNeeded()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Finder-open hides the library before the player is ready. Returning true here
        // quits the app during that gap (flash → gone). Standalone close calls terminate itself.
        if Self.preferPlayerOnly || Self.model?.standalonePlayerSession == true {
            return false
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Self.preferPlayerOnly = true
        if let model = Self.model {
            model.noteFinderOpen(urls)
        } else {
            Self.queued.append(contentsOf: urls)
        }
        Self.hideLibraryWindows()
        Self.scheduleLibrarySuppression()
    }

    static func ensureLibraryWindowIfNeeded() {
        guard preferPlayerOnly == false else { return }
        guard let model = model, model.standalonePlayerSession == false else { return }
        if NSApp.windows.contains(where: { $0.title == "MediaShelf" || $0.identifier?.rawValue.contains("library") == true }) {
            NSApp.windows.first { $0.title == "MediaShelf" }?.makeKeyAndOrderFront(nil)
            return
        }
        NotificationCenter.default.post(name: .mediashelfOpenLibraryWindow, object: nil)
    }

    static func hideLibraryWindows() {
        for window in NSApp.windows where isLibraryWindow(window) {
            window.orderOut(nil)
        }
    }

    static func scheduleLibrarySuppression() {
        suppressionWork?.cancel()
        suppressionWork = Task { @MainActor in
            for _ in 0..<12 {
                guard preferPlayerOnly || model?.standalonePlayerSession == true else { return }
                hideLibraryWindows()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    static func isLibraryWindow(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        if id.contains("player") { return false }
        if id.contains("library") { return true }
        if window.title == "播放" { return false }
        if window.title == "MediaShelf" { return true }
        return false
    }

    static func isPlayerWindow(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id.contains("player") || window.title == "播放"
    }

    private static var launchedToOpenDocuments: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventClass == AEEventClass(kCoreEventClass)
            && event.eventID == AEEventID(kAEOpenDocuments)
    }

    private static var hasFileArguments: Bool {
        ProcessInfo.processInfo.arguments.dropFirst().contains { argument in
            guard argument.hasPrefix("-") == false else { return false }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: argument, isDirectory: &isDirectory)
                && isDirectory.boolValue == false
        }
    }
}

extension Notification.Name {
    static let mediashelfOpenLibraryWindow = Notification.Name("mediashelfOpenLibraryWindow")
}
#endif

@main
struct MediaShelfApp: App {
    @StateObject private var model = AppModel()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(FinderOpenBridge.self) private var finderOpen
    @StateObject private var framekeep = AppState()
    #endif

    var body: some Scene {
        #if os(macOS)
        WindowGroup("MediaShelf", id: "library") {
            libraryRoot
        }
        .defaultSize(width: 1100, height: 720)

        WindowGroup(id: "player") {
            playerRoot
        }
        .defaultSize(width: 1100, height: 720)

        MenuBarExtra("下載與擷取", systemImage: "arrow.down.circle") {
            Button("貼上並下載") {
                framekeep.pasteAndDownload()
                revealLibraryWindow()
            }
            Button("開始擷取") {
                Task { await framekeep.beginCapture() }
                revealLibraryWindow()
            }
        }

        Settings {
            TabView {
                FavoriteMovePathsSettingsView()
                    .tabItem { Label("常用路徑", systemImage: "folder") }
                EditorAppSettingsView()
                    .tabItem { Label("剪接軟體", systemImage: "scissors") }
            }
            .environmentObject(framekeep)
            .frame(minWidth: 560, minHeight: 420)
        }
        #else
        WindowGroup {
            RootView()
                .environmentObject(model)
                .task {
                    await model.bootstrap()
                }
        }
        #endif
    }

    #if os(macOS)
    private var libraryRoot: some View {
        RootView()
            .environmentObject(model)
            .environmentObject(framekeep)
            .background(WindowAccessor())
            .background(SceneWindowRouter())
            .task { await runLaunchSetup() }
            .onReceive(NotificationCenter.default.publisher(for: .framekeepTrimDidSave)) { _ in
                Task { await model.reloadBrowser(importNewMedia: true) }
            }
    }

    private var playerRoot: some View {
        PlayerWindowRoot()
            .environmentObject(model)
            .environmentObject(framekeep)
            .background(SceneWindowRouter())
            .task { await runLaunchSetup() }
    }

    private func revealLibraryWindow() {
        if let window = NSApp.windows.first(where: { FinderOpenBridge.isLibraryWindow($0) }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            NotificationCenter.default.post(name: .mediashelfOpenLibraryWindow, object: nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func runLaunchSetup() async {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        _ = PlayableVideo.vp9HardwareDecode
        FinderOpenBridge.model = model
        if FinderOpenBridge.preferPlayerOnly {
            model.standalonePlayerSession = true
            FinderOpenBridge.hideLibraryWindows()
            FinderOpenBridge.scheduleLibrarySuppression()
        }
        var incoming = FinderOpenBridge.queued
        FinderOpenBridge.queued.removeAll()
        incoming.append(contentsOf: Self.fileArguments())
        // Document Apple Events often arrive a moment after the first scene task runs.
        if incoming.isEmpty && FinderOpenBridge.preferPlayerOnly {
            for _ in 0..<30 {
                if FinderOpenBridge.queued.isEmpty == false { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            incoming.append(contentsOf: FinderOpenBridge.queued)
            FinderOpenBridge.queued.removeAll()
        }
        if incoming.isEmpty == false {
            FinderOpenBridge.preferPlayerOnly = true
            model.standalonePlayerSession = true
            model.noteFinderOpen(incoming)
        } else if FinderOpenBridge.preferPlayerOnly == false {
            FinderOpenBridge.ensureLibraryWindowIfNeeded()
        }
        await model.bootstrap()
        await framekeep.bootstrap()
        if FinderOpenBridge.preferPlayerOnly {
            FinderOpenBridge.hideLibraryWindows()
            FinderOpenBridge.scheduleLibrarySuppression()
            // If URLs landed during bootstrap, open them now.
            let late = FinderOpenBridge.queued
            if late.isEmpty == false {
                FinderOpenBridge.queued.removeAll()
                model.noteFinderOpen(late)
            }
        }
    }

    private static func fileArguments() -> [URL] {
        ProcessInfo.processInfo.arguments.dropFirst().compactMap { argument in
            guard argument.hasPrefix("-") == false else { return nil }
            let url = URL(fileURLWithPath: argument).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue == false
            else { return nil }
            return url
        }
    }
    #endif
}

#if os(macOS)
private struct SceneWindowRouter: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .mediashelfOpenPlayerWindow)) { _ in
                // Allow opening while the asset is still loading (Finder → player shell).
                guard FinderOpenBridge.model?.selectedAsset != nil
                        || FinderOpenBridge.preferPlayerOnly
                        || FinderOpenBridge.model?.standalonePlayerSession == true
                else { return }
                // Gate shared with PlayerWindowBridge — library + player each host this router.
                PlayerWindowBridge.openPlayerWindow { id in
                    openWindow(id: id)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mediashelfClosePlayerWindow)) { _ in
                dismissWindow(id: "player")
            }
            .onReceive(NotificationCenter.default.publisher(for: .mediashelfOpenLibraryWindow)) { _ in
                guard FinderOpenBridge.preferPlayerOnly == false,
                      FinderOpenBridge.model?.standalonePlayerSession == false
                else { return }
                openWindow(id: "library")
            }
    }
}

/// Double-clicking the top bar (title + toolbar) zooms the library window, like a native title bar.
/// SwiftUI hosts the toolbar, so AppKit's own title-bar zoom never sees those clicks.
/// Clicks AppKit already handles are skipped so the zoom never toggles twice.
private enum LibraryTopBarZoom {
    private static var monitor: Any?
    private static let topBandHeight: CGFloat = 60
    private static let playerTopBandHeight: CGFloat = 96

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            guard event.clickCount == 2,
                  let window = event.window,
                  let kind = window.identifier?.rawValue,
                  kind == "library" || kind == "player",
                  let content = window.contentView
            else { return event }
            let isFullScreen = window.styleMask.contains(.fullScreen)
            // Library: zoom only (leave a real full-screen window alone).
            if kind == "library", isFullScreen { return event }
            let fromTop = window.frame.height - event.locationInWindow.y
            // The player's chrome row sits lower than a title bar, so give it a taller band.
            let band = kind == "player" ? playerTopBandHeight : topBandHeight
            guard fromTop >= 0, fromTop <= band else { return event }
            let inContent = content.convert(event.locationInWindow, from: nil)
            guard content.hitTest(inContent) != nil else { return event }
            if kind == "library" {
                window.zoom(nil)
                return event
            }
            // Player: double-click on the top bar enters / leaves real full screen.
            MainActor.assumeIsolated {
                if let model = FinderOpenBridge.model {
                    // A quick double-click on the full-screen button already toggled once; don't undo it.
                    guard Date().timeIntervalSince(model.lastPlayerFullScreenToggle) > 1.0 else { return }
                    model.togglePlayerFullScreen()
                } else if PlayerWindowBridge.isFillScreen(window) {
                    PlayerWindowBridge.exitFillScreen(window)
                } else {
                    PlayerWindowBridge.enterFillScreen(window)
                }
            }
            // Swallow the second click so the video doesn't also toggle play/pause.
            return nil
        }
    }
}

private struct WindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        LibraryTopBarZoom.install()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.title = "MediaShelf"
            window.identifier = NSUserInterfaceItemIdentifier("library")
            if FinderOpenBridge.preferPlayerOnly || FinderOpenBridge.model?.standalonePlayerSession == true {
                window.orderOut(nil)
                return
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            window.title = "MediaShelf"
            window.identifier = NSUserInterfaceItemIdentifier("library")
            if FinderOpenBridge.preferPlayerOnly || FinderOpenBridge.model?.standalonePlayerSession == true {
                window.orderOut(nil)
            }
        }
    }
}
#endif
