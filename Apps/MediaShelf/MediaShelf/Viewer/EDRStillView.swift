import SwiftUI
import CoreGraphics

#if os(macOS)
import AppKit

struct EDRStillView: NSViewRepresentable {
    var image: CGImage
    @Binding var headroom: CGFloat

    func makeNSView(context: Context) -> EDRStillNSView {
        let view = EDRStillNSView()
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 {
                headroom = value
            }
        }
        view.image = image
        return view
    }

    func updateNSView(_ view: EDRStillNSView, context: Context) {
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 {
                headroom = value
            }
        }
        view.image = image
        view.reportHeadroom()
    }
}

final class EDRStillNSView: NSView {
    var onHeadroom: ((CGFloat) -> Void)?
    var image: CGImage? {
        didSet { layer?.contents = image }
    }

    private var observers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.wantsExtendedDynamicRangeContent = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reportHeadroom()
        })
        observers.append(center.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reportHeadroom()
        })
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.wantsExtendedDynamicRangeContent = true
        reportHeadroom()
    }

    func reportHeadroom() {
        let screen = window?.screen ?? NSScreen.main
        let value = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        onHeadroom?(value)
    }

    override func layout() {
        super.layout()
        layer?.contents = image
    }
}
#else
import UIKit

struct EDRStillView: UIViewRepresentable {
    var image: CGImage
    @Binding var headroom: CGFloat

    func makeUIView(context: Context) -> EDRStillUIView {
        let view = EDRStillUIView()
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 {
                headroom = value
            }
        }
        view.image = image
        return view
    }

    func updateUIView(_ view: EDRStillUIView, context: Context) {
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 {
                headroom = value
            }
        }
        view.image = image
        view.reportHeadroom()
    }
}

final class EDRStillUIView: UIView {
    var onHeadroom: ((CGFloat) -> Void)?
    var image: CGImage? {
        didSet { layer.contents = image }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.wantsExtendedDynamicRangeContent = true
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        layer.wantsExtendedDynamicRangeContent = true
        reportHeadroom()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.contents = image
    }

    func reportHeadroom() {
        let value = window?.screen.currentEDRHeadroom
            ?? window?.screen.potentialEDRHeadroom
            ?? 1
        onHeadroom?(value)
    }
}
#endif
