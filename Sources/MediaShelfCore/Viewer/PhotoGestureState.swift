import CoreGraphics
import Foundation

public struct PhotoGestureState: Equatable, Sendable {
    public static let minimumScale: CGFloat = 1
    public static let maximumScale: CGFloat = 5
    public static let doubleTapScale: CGFloat = 2.5
    public static let pageDistance: CGFloat = 80
    public static let pageVelocity: CGFloat = 700
    public static let dismissDistance: CGFloat = 120

    public enum Signal: Equatable, Sendable {
        case boundary
        case zoom
        case page(Int)
        case dismiss
    }

    public var scale: CGFloat = 1
    public var offset: CGSize = .zero
    public var rotationDegrees: Double = 0
    public var chromeVisible: Bool = true

    private var scaleAtStart: CGFloat = 1
    private var offsetAtStart: CGSize = .zero
    private var pinchOpen = false
    private var dragOpen = false
    private var dragMode: DragMode = .undecided
    private var restingAtMaximum = false

    private enum DragMode: Equatable {
        case undecided
        case pan
        case page
        case dismiss
    }

    public init() {}

    public mutating func pinchChanged(magnification: CGFloat, anchor: CGPoint, in container: CGSize) -> Signal? {
        if pinchOpen == false {
            pinchOpen = true
            scaleAtStart = scale
            offsetAtStart = offset
        }
        let raw = scaleAtStart * magnification
        let next = min(max(raw, 0.75), Self.maximumScale)
        let signal = boundarySignal(from: scale, to: next)
        if container.width > 1, container.height > 1, scale > 0 {
            let factor = next / scale
            let center = CGPoint(x: container.width / 2, y: container.height / 2)
            offset.width = (offset.width - (anchor.x - center.x)) * factor + (anchor.x - center.x)
            offset.height = (offset.height - (anchor.y - center.y)) * factor + (anchor.y - center.y)
        }
        scale = next
        if scale <= Self.minimumScale {
            offset = .zero
        }
        return signal
    }

    public mutating func pinchEnded() {
        pinchOpen = false
        if scale < Self.minimumScale {
            scale = Self.minimumScale
            offset = .zero
        }
        scaleAtStart = scale
    }

    public mutating func dragChanged(translation: CGSize) {
        if dragOpen == false {
            dragOpen = true
            offsetAtStart = offset
            dragMode = pinchOpen || scale > 1.05 ? .pan : .undecided
        }
        if dragMode == .undecided, abs(translation.width) > 8 || abs(translation.height) > 8 {
            dragMode = abs(translation.width) > abs(translation.height) ? .page : .dismiss
        }
        switch dragMode {
        case .pan:
            offset = CGSize(
                width: offsetAtStart.width + translation.width,
                height: offsetAtStart.height + translation.height
            )
        case .page:
            offset = CGSize(width: translation.width, height: 0)
        case .dismiss:
            let pull = max(0, translation.height)
            offset = CGSize(width: 0, height: pull)
            scale = max(0.85, 1 - min(pull / 500, 0.15))
        case .undecided:
            break
        }
    }

    public mutating func dragEnded(translation: CGSize, velocity: CGSize) -> Signal? {
        let mode = dragMode
        dragOpen = false
        dragMode = .undecided
        switch mode {
        case .pan:
            offset = CGSize(
                width: offsetAtStart.width + translation.width,
                height: offsetAtStart.height + translation.height
            )
            return nil
        case .page:
            offset = .zero
            scale = Self.minimumScale
            let commit = abs(translation.width) > Self.pageDistance || abs(velocity.width) > Self.pageVelocity
            guard commit else { return nil }
            return .page(translation.width < 0 ? 1 : -1)
        case .dismiss:
            let commit = translation.height > Self.dismissDistance || velocity.height > Self.pageVelocity
            offset = .zero
            scale = Self.minimumScale
            return commit ? .dismiss : nil
        case .undecided:
            return nil
        }
    }

    public mutating func doubleTap(at point: CGPoint, in container: CGSize) -> Signal {
        if scale > 1.05 {
            scale = Self.minimumScale
            offset = .zero
        } else {
            scale = Self.doubleTapScale
            if container.width > 1, container.height > 1 {
                let center = CGPoint(x: container.width / 2, y: container.height / 2)
                offset = CGSize(
                    width: (center.x - point.x) * (scale - 1),
                    height: (center.y - point.y) * (scale - 1)
                )
            }
        }
        scaleAtStart = scale
        return .zoom
    }

    public mutating func toggleChrome() {
        chromeVisible.toggle()
    }

    public mutating func rotateChanged(degrees: Double) {
        rotationDegrees = degrees
    }

    public mutating func rotateEnded() {
        rotationDegrees = 0
    }

    public mutating func resetForNewItem() {
        self = PhotoGestureState()
    }

    /// The offset is stored in absolute points, so a window resize (e.g. entering full screen)
    /// must re-fit it to the new container or the picture drifts off-center.
    public mutating func containerResized(to container: CGSize) {
        if scale <= Self.minimumScale {
            offset = .zero
        } else {
            clampOffset(container: container)
        }
    }

    public mutating func clampOffset(container: CGSize) {
        guard scale > Self.minimumScale, container.width > 1, container.height > 1 else { return }
        let limitX = container.width * (scale - 1) / 2
        let limitY = container.height * (scale - 1) / 2
        offset.width = min(max(offset.width, -limitX), limitX)
        offset.height = min(max(offset.height, -limitY), limitY)
    }

    /// Left third rewinds, right third skips ahead. The middle belongs to chrome and transport.
    public static func skipSeconds(atX x: CGFloat, width: CGFloat) -> Double? {
        guard width > 0 else { return nil }
        if x < width / 3 { return -10 }
        if x > width * 2 / 3 { return 10 }
        return nil
    }

    private mutating func boundarySignal(from previous: CGFloat, to next: CGFloat) -> Signal? {
        let hitMax = next >= Self.maximumScale - 0.001
        if hitMax, restingAtMaximum == false, previous < Self.maximumScale - 0.05 {
            restingAtMaximum = true
            return .boundary
        }
        if hitMax == false {
            restingAtMaximum = false
        }
        if previous > 1.05, next <= Self.minimumScale {
            return .boundary
        }
        return nil
    }
}
