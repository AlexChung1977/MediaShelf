import Foundation
#if os(macOS)
import AppKit
#endif

extension Notification.Name {
    static let mediashelfOpenPlayerWindow = Notification.Name("mediashelfOpenPlayerWindow")
    static let mediashelfClosePlayerWindow = Notification.Name("mediashelfClosePlayerWindow")
}

enum PlayerWindowBridge {
    #if os(macOS)
    /// Library + player scenes both host a router; gate so we never openWindow twice.
    @MainActor private static var openInFlight = false
    #endif

    static func open() {
        NotificationCenter.default.post(name: .mediashelfOpenPlayerWindow, object: nil)
    }

    static func close() {
        NotificationCenter.default.post(name: .mediashelfClosePlayerWindow, object: nil)
    }

    #if os(macOS)
    @MainActor
    static func openPlayerWindow(using openWindow: (String) -> Void) {
        if NSApp.windows.contains(where: { isPlayerWindow($0) }) {
            bringToFront()
            return
        }
        guard openInFlight == false else { return }
        openInFlight = true
        openWindow("player")
        DispatchQueue.main.async {
            openInFlight = false
        }
        // The window is created asynchronously; keep pulling it forward so it never
        // ends up behind the library window the user just clicked in.
        scheduleBringToFront()
    }

    /// Puts the player window in front of everything else (also restores it from the Dock / hidden state).
    @MainActor
    static func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = NSApp.windows.first(where: { isPlayerWindow($0) }) else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    @MainActor
    static func scheduleBringToFront() {
        Task { @MainActor in
            for delay in [0.05, 0.2, 0.5] {
                try? await Task.sleep(for: .seconds(delay))
                // The viewer may have been closed again in the meantime — don't resurrect it.
                guard FinderOpenBridge.model?.selectedAsset != nil
                        || FinderOpenBridge.preferPlayerOnly else { return }
                bringToFront()
            }
        }
    }

    /// Sizes the standalone player window to the video's own pixel size and proportions.
    /// Scales down only when the picture wouldn't fit on screen, and up only for very small clips.
    @MainActor
    static func fitToVideo(_ size: CGSize) {
        guard size.width > 0, size.height > 0,
              let window = NSApp.windows.first(where: { isPlayerWindow($0) }),
              window.styleMask.contains(.fullScreen) == false,
              isFillScreen(window) == false,
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        else { return }
        let minimumWidth: CGFloat = 640
        let fitScale = min(visible.width * 0.9 / size.width, visible.height * 0.85 / size.height)
        let scale = min(max(1, minimumWidth / size.width), fitScale)
        let content = NSSize(
            width: (size.width * scale).rounded(),
            height: (size.height * scale).rounded()
        )
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        // Keep the top-left corner where it is, then pull the window back onto the screen.
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: true)
    }

    private struct SavedWindowState {
        var frame: NSRect
        var titleVisibility: NSWindow.TitleVisibility
        var titlebarAppearsTransparent: Bool
        var fullSizeContent: Bool
        var trafficLightsHidden: [NSWindow.ButtonType: Bool]
    }
    @MainActor private static var savedFillScreenState: [ObjectIdentifier: SavedWindowState] = [:]

    @MainActor
    static func isFillScreen(_ window: NSWindow) -> Bool {
        savedFillScreenState[ObjectIdentifier(window)] != nil
    }

    /// Fills the current screen with a borderless window without entering a native macOS
    /// full-screen Space (which can stall WindowServer / trap Cmd+Opt+Esc on GPU hangs).
    @MainActor
    static func enterFillScreen(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        guard savedFillScreenState[key] == nil,
              let screen = window.screen ?? NSScreen.main
        else { return }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        var hidden: [NSWindow.ButtonType: Bool] = [:]
        for type in buttons {
            hidden[type] = window.standardWindowButton(type)?.isHidden ?? false
        }
        savedFillScreenState[key] = SavedWindowState(
            frame: window.frame,
            titleVisibility: window.titleVisibility,
            titlebarAppearsTransparent: window.titlebarAppearsTransparent,
            fullSizeContent: window.styleMask.contains(.fullSizeContentView),
            trafficLightsHidden: hidden
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        for type in buttons {
            window.standardWindowButton(type)?.isHidden = true
        }
        // Keep normal window level so Force Quit / Activity Monitor / Cmd+Tab stay reachable.
        window.level = .normal
        NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        window.setFrame(screen.frame, display: true, animate: false)
    }

    @MainActor
    static func exitFillScreen(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        guard let saved = savedFillScreenState.removeValue(forKey: key) else {
            if savedFillScreenState.isEmpty { NSApp.presentationOptions = [] }
            return
        }
        if savedFillScreenState.isEmpty {
            NSApp.presentationOptions = []
        }
        window.titleVisibility = saved.titleVisibility
        window.titlebarAppearsTransparent = saved.titlebarAppearsTransparent
        if saved.fullSizeContent == false {
            window.styleMask.remove(.fullSizeContentView)
        }
        for (type, wasHidden) in saved.trafficLightsHidden {
            window.standardWindowButton(type)?.isHidden = wasHidden
        }
        window.setFrame(saved.frame, display: true, animate: false)
    }

    @MainActor
    static func clearPresentationOptionsIfNeeded() {
        savedFillScreenState.removeAll()
        NSApp.presentationOptions = []
    }

    @MainActor
    static func isPlayerWindow(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        if id.contains("player") { return true }
        if window.title == "播放" { return true }
        // Player chrome titles the window with the asset name — treat non-library windows carefully.
        return false
    }
    #endif
}
