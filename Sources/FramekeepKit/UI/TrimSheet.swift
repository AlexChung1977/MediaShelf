import AVKit
import SwiftUI

struct TrimSheet: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var library: LibraryService
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: TrimSession

    init(item: MediaItem) {
        _session = StateObject(wrappedValue: TrimSession(item: item))
    }

    @State private var favoriteNotice: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            previewPane
            timelinePane
            markPane
            Divider().overlay(FKColor.line)
            secondaryPane
            footer
        }
        .background(FKColor.graphite)
        .preferredColorScheme(.dark)
        .frame(minWidth: 760, minHeight: 720)
        .task {
            session.observePlayback()
            await session.loadDuration(using: library)
            await session.loadPlaybackMode()
            session.scheduleScrub(at: session.start, label: "起點", ffmpegPath: app.settings.ffmpegPath)
            await session.loadFilmstrip(ffmpegPath: app.settings.ffmpegPath)
        }
        .onDisappear { session.stop() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("剪接")
                    .font(FKFont.display(20, weight: .semibold))
                    .foregroundStyle(FKColor.paper)
                Text(session.item.title)
                    .font(FKFont.body(12))
                    .foregroundStyle(FKColor.paperMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            GhostButton(title: "選擇影片") { app.chooseTrimVideo() }
                .disabled(session.exporting)
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private var previewPane: some View {
        ZStack {
            Color.black
            if session.showsPlayer {
                PlayerHost(player: session.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scaleEffect(session.previewScale)
            } else if let image = session.scrubImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scaleEffect(session.previewScale)
                    .id(session.scrubRevision)
            }
            if session.isPlayingPreview == false {
                VStack {
                    HStack {
                        Text(previewCaption)
                            .font(FKFont.body(11, weight: .medium))
                            .foregroundStyle(FKColor.paper)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(10)
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 280)
        .frame(maxHeight: .infinity)
        .background(Color.black)
        .contentShape(Rectangle())
        .gesture(
            MagnificationGesture()
                .onChanged { value in
                    session.previewScale = min(3, max(0.5, value))
                }
                .onEnded { _ in
                    withAnimation(.easeOut(duration: 0.18)) {
                        if session.previewScale < 1.05 || session.previewScale > 2.8 {
                            session.previewScale = 1
                        }
                    }
                }
        )
        .onTapGesture(count: 2) {
            withAnimation(.easeOut(duration: 0.18)) {
                session.previewScale = 1
            }
        }
        .padding(.horizontal, 20)
    }

    private var timelinePane: some View {
        VStack(spacing: 8) {
            TrimFilmstrip(
                frames: session.filmstrip,
                playhead: session.playhead,
                isLoading: session.filmstripLoading
            ) { seconds in
                session.preview(at: seconds, ffmpegPath: app.settings.ffmpegPath)
            }

            TrimProgressBar(
                playhead: session.playhead,
                duration: sliderMax,
                selection: (session.start, session.end),
                onSeek: { session.preview(at: $0, ffmpegPath: app.settings.ffmpegPath) }
            )

            TrimTransportBar(
                isPlaying: session.isPlayingPreview,
                onNudge: { delta in
                    session.nudge(by: delta, ffmpegPath: app.settings.ffmpegPath)
                },
                onPlay: {
                    if session.isPlayingPreview {
                        session.stopPreviewPlayback()
                    } else {
                        session.playSelection(ffmpegPath: app.settings.ffmpegPath)
                    }
                }
            )
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    /// Primary action: park the playhead, then mark that moment as In or Out.
    private var markPane: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                AmberButton(title: "設為起點", prominent: true) {
                    session.setStartToPlayhead(ffmpegPath: app.settings.ffmpegPath)
                }
                .disabled(session.exporting)

                Text(Self.clock(session.playhead))
                    .font(FKFont.display(28, weight: .semibold))
                    .foregroundStyle(FKColor.paper)
                    .monospacedDigit()
                    .frame(minWidth: 120)

                AmberButton(title: "設為終點", prominent: true) {
                    session.setEndToPlayhead(ffmpegPath: app.settings.ffmpegPath)
                }
                .disabled(session.exporting)
            }

            HStack(spacing: 16) {
                markChip(title: "起點", seconds: session.start) {
                    session.preview(at: session.start, ffmpegPath: app.settings.ffmpegPath)
                }
                Text("→")
                    .foregroundStyle(FKColor.paperFaint)
                markChip(title: "終點", seconds: session.end) {
                    session.preview(at: session.end, ffmpegPath: app.settings.ffmpegPath)
                }
                Text("長度 \(Self.clock(session.end - session.start))")
                    .font(FKFont.body(12, weight: .medium))
                    .foregroundStyle(FKColor.amber)
                    .monospacedDigit()
                Spacer(minLength: 0)
                if session.segments.count > 1 {
                    Text("共 \(session.segments.count) 段 · \(Self.clock(session.totalLength))")
                        .font(FKFont.body(11))
                        .foregroundStyle(FKColor.paperMuted)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func markChip(title: String, seconds: Double, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(FKFont.body(11))
                    .foregroundStyle(FKColor.paperFaint)
                Text(Self.clock(seconds))
                    .font(FKFont.body(13, weight: .semibold))
                    .foregroundStyle(FKColor.paper)
                    .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .frame(minHeight: FKTouch.minTarget)
            .background(FKColor.graphitePanel)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(FKColor.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("跳到\(title)")
        .disabled(session.exporting)
    }

    private var secondaryPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            segmentList
            Text("輸出選項")
                .font(FKFont.body(12, weight: .medium))
                .foregroundStyle(FKColor.paperMuted)
            outputOptions
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var outputOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("輸出名稱", text: $session.outputTitle)
                .textFieldStyle(.roundedBorder)
            HStack {
                TextField(defaultOutputDirectory.path, text: $settings.trimOutputDirectory)
                    .textFieldStyle(.roundedBorder)
                AmberButton(title: "選擇…", prominent: false, action: chooseOutputFolder)
                if settings.trimOutputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    GhostButton(title: "來源資料夾") {
                        settings.trimOutputDirectory = ""
                    }
                }
            }
            favoritePathsRow
            Text(outputLocationCaption)
                .font(FKFont.body(11))
                .foregroundStyle(FKColor.paperFaint)
                .lineLimit(2)
                .truncationMode(.middle)
            if let favoriteNotice {
                Text(favoriteNotice)
                    .font(FKFont.body(11))
                    .foregroundStyle(FKColor.amber)
            }
            Toggle("精確對到影格（重新編碼，較慢）", isOn: $session.accurate)
                .toggleStyle(.checkbox)
                .foregroundStyle(FKColor.paper)
                .disabled(session.exporting)
            Text(session.accurate
                 ? "起點與終點會準確對到你設的位置，但輸出較慢。"
                 : "直接裁切，速度快。起點可能對到附近的關鍵幀。")
                .font(FKFont.body(11))
                .foregroundStyle(FKColor.paperFaint)
        }
    }

    private var favoritePathsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("最愛路徑")
                    .font(FKFont.body(11))
                    .foregroundStyle(FKColor.paperFaint)
                Spacer(minLength: 0)
                GhostButton(title: "加入目前路徑", compact: true, action: addCurrentOutputToFavorites)
                    .disabled(canAddCurrentOutputFavorite == false || session.exporting)
                GhostButton(title: "加入…", compact: true, action: addFavoriteFolder)
                    .disabled(
                        settings.folderFavorites.count >= AppSettings.folderFavoriteLimit
                            || session.exporting
                    )
            }
            if settings.folderFavorites.isEmpty {
                Text("還沒有最愛。剪接與移動檔案共用同一組路徑。")
                    .font(FKFont.body(11))
                    .foregroundStyle(FKColor.paperFaint)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(settings.folderFavorites) { favorite in
                            favoritePathChip(favorite)
                        }
                    }
                }
            }
        }
    }

    private func favoritePathChip(_ favorite: FolderFavorite) -> some View {
        let selected = isSelectedFavorite(favorite)
        return HStack(spacing: 4) {
            Button {
                settings.trimOutputDirectory = favorite.path
                favoriteNotice = nil
            } label: {
                Text(favorite.name)
                    .font(FKFont.body(11, weight: .medium))
                    .foregroundStyle(selected ? FKColor.graphite : FKColor.paper)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background(selected ? FKColor.amber : FKColor.graphitePanel)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(favorite.path)
            .disabled(session.exporting)

            Button {
                settings.removeFolderFavorite(favorite.id)
                favoriteNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(FKColor.paperMuted)
                    .frame(width: 22, height: 22)
                    .background(FKColor.graphitePanel)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("移除最愛")
            .disabled(session.exporting)
        }
    }

    private var canAddCurrentOutputFavorite: Bool {
        let path = resolvedOutputDirectory.standardizedFileURL.path
        guard path.isEmpty == false else { return false }
        guard settings.folderFavorites.count < AppSettings.folderFavoriteLimit else { return false }
        return settings.folderFavorites.contains {
            URL(fileURLWithPath: $0.path).standardizedFileURL.path == path
        } == false
    }

    private func isSelectedFavorite(_ favorite: FolderFavorite) -> Bool {
        let current = resolvedOutputDirectory.standardizedFileURL.path
        return URL(fileURLWithPath: favorite.path).standardizedFileURL.path == current
    }

    private func addCurrentOutputToFavorites() {
        favoriteNotice = settings.addFolderFavorite(resolvedOutputDirectory)
    }

    private func addFavoriteFolder() {
        let panel = NSOpenPanel()
        panel.title = "加入最愛路徑"
        panel.prompt = "加入"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = resolvedOutputDirectory
        let apply: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            DispatchQueue.main.async {
                favoriteNotice = settings.addFolderFavorite(url)
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: apply)
        } else {
            panel.begin(completionHandler: apply)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.exporting {
                ProgressView(value: session.progress)
                    .tint(FKColor.amber)
            }
            if let error = session.error {
                Text(error)
                    .font(FKFont.body(12))
                    .foregroundStyle(FKColor.danger)
                    .lineLimit(3)
            }
            HStack(spacing: 10) {
                if session.segments.count > 1 {
                    GhostButton(title: "依序預覽") {
                        session.playAllSelections(ffmpegPath: app.settings.ffmpegPath)
                    }
                    .disabled(session.exporting)
                }
                Spacer()
                GhostButton(title: "取消") {
                    session.cancelExport()
                    dismiss()
                }
                AmberButton(title: session.exporting ? "剪接中…" : "輸出", enabled: canExport) {
                    Task { await export() }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .background(FKColor.graphiteElevated)
    }

    private var previewCaption: String {
        if !session.scrubCaption.isEmpty {
            return session.scrubCaption
        }
        if session.showsPlayer {
            return "預覽"
        }
        return "正在讀取預覽…"
    }

    private var segmentList: some View {
        HStack(spacing: 8) {
            Text("片段")
                .font(FKFont.body(12, weight: .medium))
                .foregroundStyle(FKColor.paperMuted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(session.segments.enumerated()), id: \.element.id) { index, segment in
                        Button {
                            session.selectSegment(index)
                            session.preview(at: segment.start, ffmpegPath: app.settings.ffmpegPath)
                        } label: {
                            HStack(spacing: 6) {
                                Text("\(index + 1)")
                                    .font(FKFont.body(11, weight: .semibold))
                                    .foregroundStyle(index == session.selectedIndex ? FKColor.graphite : FKColor.paperMuted)
                                Text("\(Self.clock(segment.start))–\(Self.clock(segment.end))")
                                    .font(FKFont.body(11))
                                    .foregroundStyle(index == session.selectedIndex ? FKColor.graphite : FKColor.paper)
                                    .monospacedDigit()
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 28)
                            .background(index == session.selectedIndex ? FKColor.amber : FKColor.graphitePanel)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(session.exporting)
                        .contextMenu {
                            if session.segments.count > 1 {
                                Button("刪除這段", role: .destructive) {
                                    session.removeSegment(at: index, ffmpegPath: app.settings.ffmpegPath)
                                }
                            }
                        }
                    }
                }
            }
            GhostButton(title: "加一段", compact: true) {
                session.addSegment(ffmpegPath: app.settings.ffmpegPath)
            }
            .disabled(session.exporting)
        }
    }

    private var canExport: Bool {
        !session.exporting
            && session.item.exists
            && session.segments.contains(where: { $0.length >= 0.1 })
    }

    private var sliderMax: Double {
        max(session.duration, 0.2)
    }

    /// Empty setting means "next to the original video".
    private var defaultOutputDirectory: URL {
        session.item.fileURL.deletingLastPathComponent()
    }

    private var resolvedOutputDirectory: URL {
        let raw = settings.trimOutputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return defaultOutputDirectory }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    private var outputLocationCaption: String {
        "多段會合成為單一檔案，存到 \(resolvedOutputDirectory.path)。"
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.title = "選擇剪接輸出位置"
        panel.prompt = "選擇"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = resolvedOutputDirectory
        let apply: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            DispatchQueue.main.async {
                settings.trimOutputDirectory = url.path
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: apply)
        } else {
            panel.begin(completionHandler: apply)
        }
    }

    private func export() async {
        session.exporting = true
        session.progress = 0
        session.error = nil
        session.player.pause()
        do {
            let segments = session.segments.filter { $0.length >= 0.1 }
            let file = try await VideoTrimmer.export(
                VideoTrimmer.Request(
                    source: session.item.fileURL,
                    segments: segments,
                    ffmpegPath: app.settings.ffmpegPath,
                    accurate: session.accurate
                ),
                onStart: { handle in
                    Task { @MainActor in
                        session.exportHandle = handle
                    }
                }
            ) { fraction in
                Task { @MainActor in
                    session.progress = fraction
                }
            }
            let saved = try library.saveTrimmedFile(
                of: session.item,
                file: file,
                title: session.outputTitle,
                directory: resolvedOutputDirectory
            )
            NotificationCenter.default.post(name: .framekeepTrimDidSave, object: saved)
            app.banner = "剪接已存到 \(saved.deletingLastPathComponent().path)"
            dismiss()
        } catch {
            session.error = error.localizedDescription
            session.exporting = false
        }
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

private struct TrimTransportBar: View {
    var isPlaying: Bool
    var onNudge: (Double) -> Void
    var onPlay: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            nudgeButton("−30", -30)
            nudgeButton("−10", -10)
            nudgeButton("−1", -1)
            nudgeButton("−0.1", -0.1)
            Button(action: onPlay) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FKColor.graphite)
                    .frame(width: 44, height: FKTouch.minTarget)
                    .background(FKColor.amber)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isPlaying ? "暫停" : "播放目前片段")
            nudgeButton("+0.1", 0.1)
            nudgeButton("+1", 1)
            nudgeButton("+10", 10)
            nudgeButton("+30", 30)
            Spacer(minLength: 0)
        }
    }

    private func nudgeButton(_ title: String, _ delta: Double) -> some View {
        Button {
            onNudge(delta)
        } label: {
            Text(title)
                .font(FKFont.body(12, weight: .medium))
                .foregroundStyle(FKColor.paper)
                .frame(minWidth: 40)
                .padding(.horizontal, 6)
                .frame(minHeight: FKTouch.minTarget)
                .background(FKColor.graphitePanel)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(FKColor.line, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(delta < 0
              ? "往前 \(String(format: "%g", abs(delta))) 秒"
              : "往後 \(String(format: "%g", delta)) 秒")
    }
}

private struct TrimFilmstrip: View {
    var frames: [TrimFilmstripFrame]
    var playhead: Double
    var isLoading: Bool
    var onSeek: (Double) -> Void

    var body: some View {
        Group {
            if frames.isEmpty && !isLoading {
                Text("影片時長不足，或預覽尚未就緒。")
                    .font(FKFont.body(11))
                    .foregroundStyle(FKColor.paperFaint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ZStack(alignment: .topTrailing) {
                    // Keep the strip scrolled to the frame nearest the progress playhead.
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 6) {
                                ForEach(frames) { frame in
                                    filmstripCell(frame)
                                        .id(frame.id)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(height: 72)
                        .onAppear { scrollToPlayhead(proxy: proxy, animated: false) }
                        .onChange(of: playhead) { _ in
                            scrollToPlayhead(proxy: proxy, animated: true)
                        }
                        .onChange(of: frames.count) { _ in
                            scrollToPlayhead(proxy: proxy, animated: false)
                        }
                    }
                    if isLoading {
                        Text("載入中…")
                            .font(FKFont.body(10))
                            .foregroundStyle(FKColor.paperFaint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.45))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(4)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    private func scrollToPlayhead(proxy: ScrollViewProxy, animated: Bool) {
        guard let mark = frames.min(by: { abs($0.seconds - playhead) < abs($1.seconds - playhead) })
        else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo(mark.id, anchor: .center)
            }
        } else {
            proxy.scrollTo(mark.id, anchor: .center)
        }
    }

    private func filmstripCell(_ frame: TrimFilmstripFrame) -> some View {
        let active = isActive(frame.seconds)
        return Button {
            onSeek(frame.seconds)
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(FKColor.graphitePanel)
                    if let image = frame.image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 96, height: 54)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(active ? FKColor.amber : FKColor.line, lineWidth: active ? 2 : 1)
                )
                Text(TrimSession.clockLabel(frame.seconds))
                    .font(FKFont.body(10, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? FKColor.amber : FKColor.paperMuted)
                    .monospacedDigit()
            }
            .frame(minHeight: FKTouch.minTarget + 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("跳到 \(TrimSession.clockLabel(frame.seconds))")
    }

    private func isActive(_ seconds: Double) -> Bool {
        guard frames.count > 1 else { return frames.first?.seconds == seconds }
        let closest = frames.min(by: { abs($0.seconds - playhead) < abs($1.seconds - playhead) })
        let step = max(1, (frames.last?.seconds ?? 0) / Double(frames.count - 1))
        return closest?.seconds == seconds && abs(seconds - playhead) <= step / 2 + 0.05
    }
}

struct TrimFilmstripFrame: Identifiable, Equatable {
    var id: Double { seconds }
    var seconds: Double
    var image: NSImage?
}

/// Player-style scrubber: drag to move the playhead. The amber band is the current
/// segment only — start / end are set with the buttons above, not by dragging handles.
private struct TrimProgressBar: View {
    var playhead: Double
    var duration: Double
    var selection: (Double, Double)
    var onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let span = max(duration, 0.2)
            let fraction = min(max(playhead / span, 0), 1)
            let startFraction = min(max(selection.0 / span, 0), 1)
            let endFraction = min(max(selection.1 / span, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: 4)
                Capsule()
                    .fill(FKColor.amber.opacity(0.45))
                    .frame(
                        width: max(4, width * CGFloat(endFraction - startFraction)),
                        height: 4
                    )
                    .offset(x: width * CGFloat(startFraction))
                Capsule()
                    .fill(Color.white)
                    .frame(width: max(4, width * CGFloat(fraction)), height: 4)
                Circle()
                    .fill(Color.white)
                    .frame(width: 18, height: 18)
                    .offset(x: min(max(0, width * CGFloat(fraction) - 9), width - 18))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { sample in
                        let x = min(max(0, sample.location.x), width)
                        onSeek(span * Double(x / width))
                    }
            )
            .accessibilityLabel("進度")
            .accessibilityValue(TrimSession.clockLabel(playhead))
        }
        .frame(height: 36)
    }
}

private struct PlayerHost: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }
}

@MainActor
final class TrimSession: ObservableObject {
    let item: MediaItem
    let player: AVPlayer
    @Published var duration: Double
    @Published var segments: [VideoTrimmer.Segment]
    @Published var selectedIndex: Int = 0
    @Published var playhead: Double = 0
    @Published var outputTitle: String
    @Published var accurate = false
    @Published var exporting = false
    @Published var progress: Double = 0
    @Published var error: String?
    @Published var scrubImage: NSImage?
    @Published var scrubCaption = ""
    @Published var scrubRevision = 0
    @Published var isPlayingPreview = false
    @Published var previewScale: CGFloat = 1
    @Published private(set) var canUseNativePreview = false
    @Published private(set) var filmstrip: [TrimFilmstripFrame] = []
    @Published private(set) var filmstripLoading = false
    var exportHandle: ProcessRunner.Handle?

    var showsPlayer: Bool {
        isPlayingPreview || canUseNativePreview
    }

    private var filmstripTask: Task<Void, Never>?
    private var timeToken: Any?
    private var playingSelection = false
    private var playQueue: [VideoTrimmer.Segment] = []
    private var activePlayEnd: Double?
    private var playToken = 0
    private var acceptPlaybackTime = false
    private var nativePlayback = true
    private var playbackModeLoaded = false
    private var proxyPlayback = false
    private var proxyOrigin: [(sourceStart: Double, length: Double)] = []
    private var proxyTask: Task<Void, Never>?
    private var proxyURL: URL?
    private var scrubRequested: Double?
    private var scrubLabel = "起點"
    private var scrubInFlight = false
    private var scrubGeneration = 0
    private var scrubStopped = false

    var start: Double {
        guard segments.indices.contains(selectedIndex) else { return 0 }
        return segments[selectedIndex].start
    }

    var end: Double {
        guard segments.indices.contains(selectedIndex) else { return 0 }
        return segments[selectedIndex].end
    }

    var totalLength: TimeInterval {
        segments.reduce(0) { $0 + $1.length }
    }

    init(item: MediaItem) {
        self.item = item
        let known = item.duration ?? 0
        duration = known
        let end = known > 0 ? known : 0
        segments = [VideoTrimmer.Segment(start: 0, end: end)]
        outputTitle = "\(item.title) 剪接"
        player = AVPlayer(url: item.fileURL)
    }

    func observePlayback() {
        guard timeToken == nil else { return }
        timeToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor in
                guard let self, seconds.isFinite else { return }
                guard self.playingSelection, self.acceptPlaybackTime else { return }
                if self.proxyPlayback {
                    self.playhead = self.sourceTime(forProxy: seconds)
                    return
                }
                self.playhead = seconds
                guard let limit = self.activePlayEnd, seconds >= limit - 0.05 else { return }
                if let next = self.playQueue.first {
                    self.playQueue.removeFirst()
                    self.activePlayEnd = next.end
                    self.seekAndPlay(from: next.start)
                } else {
                    self.activePlayEnd = nil
                    self.player.pause()
                    self.playingSelection = false
                    self.acceptPlaybackTime = false
                }
            }
        }
    }

    func loadPlaybackMode() async {
        guard !playbackModeLoaded else { return }
        let asset = AVURLAsset(url: item.fileURL)
        nativePlayback = (try? await asset.load(.isPlayable)) ?? false
        canUseNativePreview = nativePlayback
        playbackModeLoaded = true
        if nativePlayback {
            seek(to: playhead)
        }
    }

    func loadDuration(using library: LibraryService) async {
        guard let loaded = await library.readDuration(of: item.fileURL), loaded > 0.1 else { return }
        duration = loaded
        if segments.count == 1, segments[0].end <= 0 || segments[0].end > loaded {
            segments[0].end = loaded
        }
    }

    func loadFilmstrip(ffmpegPath: String) async {
        filmstripTask?.cancel()
        let span = duration
        guard span > 0.5 else {
            filmstrip = []
            filmstripLoading = false
            return
        }
        let marks = Self.filmstripMarks(duration: span)
        filmstrip = marks.map { TrimFilmstripFrame(seconds: $0, image: nil) }
        filmstripLoading = true
        let source = item.fileURL
        filmstripTask = Task { @MainActor in
            for (index, mark) in marks.enumerated() {
                if Task.isCancelled || scrubStopped { break }
                let data = await VideoTrimmer.previewJPEG(
                    url: source,
                    seconds: mark,
                    ffmpegPath: ffmpegPath,
                    width: 240
                )
                if Task.isCancelled || scrubStopped { break }
                if let data, let image = NSImage(data: data), filmstrip.indices.contains(index) {
                    filmstrip[index].image = image
                }
            }
            filmstripLoading = false
        }
        await filmstripTask?.value
    }

    private static func filmstripMarks(duration: Double) -> [Double] {
        guard duration > 0.5 else { return [0] }
        if duration < 2 {
            return [0, max(0, duration - 0.05)]
        }
        // About one frame every 2 minutes, but never fewer than 20 so short clips still get a strip.
        let count = max(20, Int((duration / 120).rounded(.up)))
        // Spread the frames evenly from the start to near the end.
        let last = max(0, duration - 0.05)
        return (0..<count).map { index in
            last * Double(index) / Double(count - 1)
        }
    }

    static func clockLabel(_ seconds: TimeInterval) -> String {
        clock(seconds)
    }

    func selectSegment(_ index: Int) {
        guard segments.indices.contains(index) else { return }
        selectedIndex = index
    }

    func addSegment(ffmpegPath: String) {
        let span = duration > 0 ? duration : max(end, 1)
        let preferredStart = min(max(0, playhead), max(0, span - 0.1))
        var nextStart = preferredStart
        var nextEnd = min(span, preferredStart + max(1, span * 0.1))
        if nextEnd - nextStart < 0.1 {
            nextStart = max(0, span - 1)
            nextEnd = span
        }
        segments.append(VideoTrimmer.Segment(start: nextStart, end: nextEnd))
        selectedIndex = segments.count - 1
        scheduleScrub(at: nextStart, label: "起點", ffmpegPath: ffmpegPath)
    }

    func removeSegment(at index: Int, ffmpegPath: String) {
        guard segments.count > 1, segments.indices.contains(index) else { return }
        segments.remove(at: index)
        selectedIndex = min(selectedIndex, segments.count - 1)
        scheduleScrub(at: start, label: "起點", ffmpegPath: ffmpegPath)
    }

    func setStart(_ value: Double, ffmpegPath: String) {
        guard segments.indices.contains(selectedIndex) else { return }
        let next = min(max(0, value), max(0, segments[selectedIndex].end - 0.1))
        segments[selectedIndex].start = next
        playhead = next
        scheduleScrub(at: next, label: "起點", ffmpegPath: ffmpegPath)
    }

    func setEnd(_ value: Double, ffmpegPath: String) {
        guard segments.indices.contains(selectedIndex) else { return }
        let next = min(max(segments[selectedIndex].start + 0.1, value), duration > 0 ? duration : value)
        segments[selectedIndex].end = next
        playhead = next
        scheduleScrub(at: next, label: "終點", ffmpegPath: ffmpegPath)
    }

    func preview(at seconds: Double, ffmpegPath: String) {
        let limit = duration > 0 ? duration : seconds
        let next = min(max(0, seconds), limit)
        playhead = next
        scheduleScrub(at: next, label: "位置", ffmpegPath: ffmpegPath)
    }

    func nudge(by delta: Double, ffmpegPath: String) {
        preview(at: playhead + delta, ffmpegPath: ffmpegPath)
    }

    func nearestFilmstripMark() -> Double? {
        guard !filmstrip.isEmpty else { return nil }
        return filmstrip.min(by: { abs($0.seconds - playhead) < abs($1.seconds - playhead) })?.seconds
    }

    func jumpToNearestFilmstrip(ffmpegPath: String) {
        guard let mark = nearestFilmstripMark() else { return }
        preview(at: mark, ffmpegPath: ffmpegPath)
    }

    func setStartToPlayhead(ffmpegPath: String) {
        setStart(playhead, ffmpegPath: ffmpegPath)
    }

    func setEndToPlayhead(ffmpegPath: String) {
        setEnd(playhead, ffmpegPath: ffmpegPath)
    }

    func scheduleScrub(at seconds: Double, label: String, ffmpegPath: String) {
        if playingSelection || isPlayingPreview || proxyTask != nil {
            cancelPreviewPlayback()
        }
        player.pause()
        if nativePlayback {
            seek(to: seconds)
        }
        scrubRequested = seconds
        scrubLabel = label
        scrubCaption = "\(label) \(Self.clock(seconds))"
        guard !scrubInFlight else { return }
        scrubInFlight = true
        scrubGeneration += 1
        let generation = scrubGeneration
        let source = item.fileURL
        Task {
            defer {
                if generation == self.scrubGeneration {
                    self.scrubInFlight = false
                }
            }
            while generation == scrubGeneration, !scrubStopped {
                guard let target = scrubRequested else { break }
                let caption = "\(scrubLabel) \(Self.clock(target))"
                scrubRequested = nil
                // Prefer ffmpeg stills; if missing (common with user Homebrew paths),
                // native seek already updates AVPlayer which is shown via showsPlayer.
                let data = await VideoTrimmer.previewJPEG(url: source, seconds: target, ffmpegPath: ffmpegPath)
                guard generation == scrubGeneration, !scrubStopped else { return }
                if scrubRequested != nil { continue }
                if let data, let image = NSImage(data: data) {
                    scrubImage = image
                    scrubCaption = caption
                    scrubRevision += 1
                } else if !self.nativePlayback {
                    scrubCaption = "無法讀取預覽影格"
                } else {
                    scrubCaption = caption
                }
                if scrubRequested == nil { break }
            }
            if generation == scrubGeneration, scrubRequested != nil, !scrubStopped {
                scrubInFlight = false
                scheduleScrub(at: scrubRequested ?? seconds, label: scrubLabel, ffmpegPath: ffmpegPath)
            }
        }
    }

    func playSelection(ffmpegPath: String) {
        guard segments.indices.contains(selectedIndex) else { return }
        let segment = segments[selectedIndex]
        guard segment.length >= 0.1 else { return }
        startPreview(segments: [segment], ffmpegPath: ffmpegPath)
    }

    /// Stops an in-progress selection preview and parks the still on the current playhead.
    func stopPreviewPlayback() {
        let seconds = playhead
        cancelPreviewPlayback()
        player.pause()
        if nativePlayback {
            seek(to: seconds)
        }
        scrubCaption = "位置 \(Self.clock(seconds))"
    }

    func playAllSelections(ffmpegPath: String) {
        let queue = segments.filter { $0.length >= 0.1 }
        guard !queue.isEmpty else { return }
        startPreview(segments: queue, ffmpegPath: ffmpegPath)
    }

    func cancelExport() {
        exportHandle?.terminate()
        exportHandle = nil
        exporting = false
    }

    func stop() {
        scrubStopped = true
        filmstripTask?.cancel()
        filmstripTask = nil
        filmstripLoading = false
        cancelPreviewPlayback()
        player.pause()
        if let proxyURL {
            try? FileManager.default.removeItem(at: proxyURL)
            self.proxyURL = nil
        }
        if let timeToken {
            player.removeTimeObserver(timeToken)
            self.timeToken = nil
        }
    }

    private func startPreview(segments queue: [VideoTrimmer.Segment], ffmpegPath: String) {
        Task {
            if !playbackModeLoaded {
                await loadPlaybackMode()
            }
            if nativePlayback {
                beginNativePlay(queue: queue)
            } else {
                beginProxyPlay(segments: queue, ffmpegPath: ffmpegPath)
            }
        }
    }

    private func beginNativePlay(queue: [VideoTrimmer.Segment]) {
        guard let first = queue.first else { return }
        cancelPreviewPlayback()
        restoreSourceItem()
        isPlayingPreview = true
        proxyPlayback = false
        proxyOrigin = []
        playingSelection = true
        playQueue = Array(queue.dropFirst())
        activePlayEnd = first.end
        seekAndPlay(from: first.start)
    }

    private func beginProxyPlay(segments queue: [VideoTrimmer.Segment], ffmpegPath: String) {
        cancelPreviewPlayback()
        isPlayingPreview = false
        proxyPlayback = false
        scrubCaption = "正在準備預覽…"
        let source = item.fileURL
        proxyTask = Task { @MainActor in
            let file = await VideoTrimmer.makePreview(url: source, segments: queue, ffmpegPath: ffmpegPath)
            guard !Task.isCancelled else {
                if let file { try? FileManager.default.removeItem(at: file) }
                return
            }
            guard let file else {
                scrubCaption = "無法預覽這個影片。"
                return
            }
            if let previous = proxyURL {
                try? FileManager.default.removeItem(at: previous)
            }
            proxyURL = file
            proxyOrigin = queue.map { (sourceStart: $0.start, length: $0.length) }
            player.replaceCurrentItem(with: AVPlayerItem(url: file))
            proxyPlayback = true
            playingSelection = true
            acceptPlaybackTime = true
            activePlayEnd = nil
            playQueue = []
            isPlayingPreview = true
            player.play()
        }
    }

    private func cancelPreviewPlayback() {
        playToken += 1
        acceptPlaybackTime = false
        playingSelection = false
        playQueue = []
        activePlayEnd = nil
        proxyTask?.cancel()
        proxyTask = nil
        scrubGeneration += 1
        scrubRequested = nil
        scrubInFlight = false
        isPlayingPreview = false
    }

    private func restoreSourceItem() {
        guard proxyURL != nil else { return }
        player.replaceCurrentItem(with: AVPlayerItem(url: item.fileURL))
    }

    private func sourceTime(forProxy seconds: Double) -> Double {
        var cursor = 0.0
        for part in proxyOrigin {
            if seconds <= cursor + part.length {
                return part.sourceStart + max(0, seconds - cursor)
            }
            cursor += part.length
        }
        if let last = proxyOrigin.last {
            return last.sourceStart + last.length
        }
        return seconds
    }

    private func seekAndPlay(from seconds: Double) {
        playToken += 1
        let token = playToken
        acceptPlaybackTime = false
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, finished, token == self.playToken, self.playingSelection else { return }
                self.acceptPlaybackTime = true
                self.player.play()
            }
        }
    }

    private func seek(to seconds: Double) {
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: CMTime(seconds: 0.2, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.2, preferredTimescale: 600))
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }
}
