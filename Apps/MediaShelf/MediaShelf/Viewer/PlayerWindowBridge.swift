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
