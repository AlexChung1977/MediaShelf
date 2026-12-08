import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Standalone playback window. Closing it leaves the library window alone.
struct PlayerWindowRoot: View {
    @EnvironmentObject private var model: AppModel
    #if os(macOS)
    @Environment(\.dismissWindow) private var dismissWindow
    #endif

    var body: some View {
        Group {
            if let asset = model.selectedAsset {
                ViewerView(asset: asset)
            } else {
                ZStack {
                    Color.black
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                        Text(model.statusMessage.isEmpty ? "正在開啟…" : model.statusMessage)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let progress = model.busyProgress {
                VStack(spacing: 8) {
                    Text(model.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    ProgressView(value: min(max(progress, 0), 1))
                        .progressViewStyle(.linear)
                        .tint(ShelfTheme.accent)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 480)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 24)
            }
        }
        .frame(minWidth: 480, minHeight: 270)
        .preferredColorScheme(.dark)
        .tint(ShelfTheme.accent)
        .background(ShelfTheme.canvas)
        #if os(macOS)
        .background(PlayerWindowChrome(
            title: model.selectedAsset?.displayName ?? "播放",
            keepVisible: model.selectedAsset != nil
                || model.standalonePlayerSession
                || FinderOpenBridge.preferPlayerOnly
        ))
        .onReceive(NotificationCenter.default.publisher(for: .mediashelfClosePlayerWindow)) { _ in
            guard model.standalonePlayerSession == false,
                  FinderOpenBridge.preferPlayerOnly == false,
                  model.selectedAsset == nil
            else { return }
            dismissWindow(id: "player")
        }
        #endif
    }
}

#if os(macOS)
private struct PlayerWindowChrome: NSViewRepresentable {
    var title: String
    /// Finder open shows this window before the asset finishes loading — never hide during that.
    var keepVisible: Bool
    @EnvironmentObject private var model: AppModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            apply(to: view.window, coordinator: context.coordinator, orderFront: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.model = model
        DispatchQueue.main.async {
            let window = nsView.window
            apply(to: window, coordinator: context.coordinator, orderFront: window?.isVisible != true)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    /// Runs one run-loop turn after the SwiftUI update, so `title`/`keepVisible` captured by this
    /// struct may already be stale (e.g. the viewer just closed) — read the live model instead.
    private func apply(to window: NSWindow?, coordinator: Coordinator, orderFront: Bool) {
        guard let window else { return }
        let model = coordinator.model
        window.title = model.selectedAsset?.displayName ?? "播放"
        window.identifier = NSUserInterfaceItemIdentifier("player")
        // SwiftUI's window controller keeps using this window after close. Releasing it on
        // close (and replacing SwiftUI's delegate) leaves a dangling pointer → objc_retain crash.
        window.isReleasedWhenClosed = false
        coordinator.observe(window)
        let keepVisible = model.selectedAsset != nil
            || model.standalonePlayerSession
            || FinderOpenBridge.preferPlayerOnly
        guard keepVisible else { return }
        if orderFront {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    final class Coordinator: NSObject {
        var model: AppModel
        private var closingFromModel = false
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        init(model: AppModel) {
            self.model = model
        }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        /// Watches for the user closing the window, and for full screen starting or ending
        /// (from the title bar button or the in-player one), without taking over SwiftUI's delegate.
        func observe(_ window: NSWindow) {
            guard observedWindow !== window else { return }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers = []
            observedWindow = window
            closingFromModel = false
            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.closingFromModel == false else { return }
                    self.closingFromModel = true
                    self.model.closeViewer()
                }
            })
            observers.append(center.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.playerWindowFullScreenDidChange(true) }
            })
            observers.append(center.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.playerWindowFullScreenDidChange(false) }
            })
            // The window may already be full screen when this observer is attached.
            let isFullScreen = window.styleMask.contains(.fullScreen)
            MainActor.assumeIsolated { model.playerWindowFullScreenDidChange(isFullScreen) }
        }
    }
}
#endif
