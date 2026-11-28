import SwiftUI

/// Download, capture, trim, and settings. The FrameKeep library screen stays out.
public struct FramekeepToolsView: View {
    @EnvironmentObject private var app: AppState
    @State private var page: Page = .download

    public init() {}

    private enum Page: String, CaseIterable, Identifiable {
        case download
        case capture
        case settings

        var id: String { rawValue }

        var title: String {
            switch self {
            case .download: return "下載"
            case .capture: return "擷取"
            case .settings: return "設定"
            }
        }

        var symbol: String {
            switch self {
            case .download: return "arrow.down.circle"
            case .capture: return "record.circle"
            case .settings: return "gearshape"
            }
        }
    }

    public var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 176, max: 220)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environmentObject(app.settings)
        .environmentObject(app.queue)
        .environmentObject(app.library)
        .environmentObject(app.capture)
        .environmentObject(app.toolchain)
        .sheet(isPresented: $app.showingSetup) {
            SetupRequiredView()
                .environmentObject(app)
                .environmentObject(app.settings)
                .environmentObject(app.toolchain)
        }
        .onAppear(perform: applySelectedPage)
        .onChange(of: page) { newPage in
            switch newPage {
            case .download: app.selected = .home
            case .capture: app.selected = .capture
            case .settings: app.selected = .settings
            }
        }
        .onChange(of: app.selected) { selected in
            switch selected {
            case .home: page = .download
            case .capture: page = .capture
            case .settings: page = .settings
            case .library: break
            }
        }
        .preferredColorScheme(.dark)
    }

    private func applySelectedPage() {
        switch app.selected {
        case .home: page = .download
        case .capture: page = .capture
        case .settings: page = .settings
        case .library: break
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch page {
        case .download:
            HomeView()
        case .capture:
            CaptureView()
        case .settings:
            SettingsView()
        }
    }
}

/// Download or capture inside another app's window. No second sidebar and no trim button.
public struct FramekeepWorkPane: View {
    @EnvironmentObject private var app: AppState

    public init() {}

    public var body: some View {
        Group {
            if app.selected == .settings {
                SettingsView()
            } else if app.libraryTool == .capture {
                CaptureView()
            } else {
                HomeView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environmentObject(app.settings)
        .environmentObject(app.queue)
        .environmentObject(app.library)
        .environmentObject(app.capture)
        .environmentObject(app.toolchain)
        .sheet(isPresented: $app.showingSetup) {
            SetupRequiredView()
                .environmentObject(app)
                .environmentObject(app.settings)
                .environmentObject(app.toolchain)
        }
    }
}

public struct FramekeepMenuCommands: View {
    @EnvironmentObject private var app: AppState

    public init() {}

    public var body: some View {
        Button("貼上並下載", action: app.pasteAndDownload)
        Button("開始擷取") {
            Task { await app.beginCapture() }
        }
    }
}
