import SwiftUI
import MediaShelfCore
#if os(macOS)
import AppKit
#endif

#if os(macOS)
@MainActor
final class FinderOpenBridge: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    static var queued: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        if let model = Self.model {
            model.noteFinderOpen(urls)
        } else {
            Self.queued.append(contentsOf: urls)
        }
    }
}
#endif

@main
struct MediaShelfApp: App {
    @StateObject private var model = AppModel()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(FinderOpenBridge.self) private var finderOpen
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .task {
                    #if os(macOS)
                    // A package executable is not an app bundle, so macOS treats it as a
                    // background process unless it asks to become a regular app.
                    NSApplication.shared.setActivationPolicy(.regular)
                    NSApplication.shared.activate()
                    _ = PlayableVideo.vp9HardwareDecode
                    FinderOpenBridge.model = model
                    var incoming = FinderOpenBridge.queued
                    FinderOpenBridge.queued.removeAll()
                    incoming.append(contentsOf: Self.fileArguments())
                    if incoming.isEmpty == false {
                        model.noteFinderOpen(incoming)
                    }
                    #endif
                    await model.bootstrap()
                }
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        #endif
    }

    #if os(macOS)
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
