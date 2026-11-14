import SwiftUI
import MediaShelfCore

struct PhotoCanvas: View {
    let image: CGImage
    let itemID: UUID
    var imageToken: UUID?
    var previous: CGImage?
    var next: CGImage?
    var canGoBack = false
    var canGoForward = false
    var slideToken = 0
    var slideDelta = 0
    @Binding var headroom: CGFloat
    @Binding var chromeVisible: Bool
    var onPage: (Int) -> Void
    var onDismiss: () -> Void
    var onSignal: (PhotoGestureState.Signal) -> Void

    @State private var gesture = PhotoGestureState()
    @State private var singleTap: Task<Void, Never>?
    @State private var slideX: CGFloat = 0
    @State private var slideTicket = 0
    @State private var sliding = false
    @State private var viewport: CGFloat = 0
    @State private var pinned: CGImage?
    @State private var holdBlank = false
    @State private var hideNeighbor = 0
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height
            let transforming = gesture.scale > 1.05 || gesture.scale < 0.98 || abs(gesture.rotationDegrees) > 0.5 || abs(gesture.offset.height) > 1
            ZStack {
                Color.black
                if transforming {
                    still(pinned ?? image)
                        .frame(width: width, height: height)
                        .scaleEffect(gesture.scale)
                        .offset(gesture.offset)
                        .rotationEffect(.degrees(gesture.rotationDegrees))
                } else {
                    if hideNeighbor != -1, let previous {
                        still(previous)
                            .frame(width: width, height: height)
                            .offset(x: slideX - width)
                    }
                    Group {
                        if holdBlank {
                            Color.black
                        } else {
                            still(pinned ?? image)
                        }
                    }
                    .frame(width: width, height: height)
                    .offset(x: slideX)
                    if hideNeighbor != 1, let next {
                        still(next)
                            .frame(width: width, height: height)
                            .offset(x: slideX + width)
                    }
                }
            }
            .frame(width: width, height: height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(magnify(in: geo.size))
            .simultaneousGesture(drag(in: geo.size))
            .simultaneousGesture(rotate())
            .simultaneousGesture(tap(count: 1))
            .simultaneousGesture(tap(count: 2))
            .onAppear { viewport = width }
            .onChange(of: width) { _, new in viewport = new }
        }
        .onChange(of: itemID) { _, _ in
            gesture.resetForNewItem()
        }
        .onChange(of: imageToken) { _, token in
            guard let token, token == itemID else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pinned = nil
                holdBlank = false
                hideNeighbor = 0
            }
        }
        .onChange(of: slideToken) { _, token in
            guard token > 0, slideDelta != 0 else { return }
            beginSlide(delta: slideDelta, width: viewport)
        }
    }

    @ViewBuilder
    private func still(_ image: CGImage) -> some View {
        EDRStillView(image: image, headroom: $headroom)
    }

    private func magnify(in container: CGSize) -> some Gesture {
        makeMagnify().onChanged { value in
            if let signal = gesture.pinchChanged(
                magnification: value.magnification,
                anchor: value.startLocation,
                in: container
            ) {
                onSignal(signal)
            }
        }
        .onEnded { _ in
            gesture.pinchEnded()
            gesture.clampOffset(container: container)
        }
    }

    private func drag(in container: CGSize) -> some Gesture {
        makeDrag()        .onChanged { value in
            if sliding {
                slideTicket += 1
                sliding = false
            }
            gesture.dragChanged(translation: value.translation)
            guard gesture.scale <= 1.05, abs(gesture.offset.height) < 1 else { return }
            var x = gesture.offset.width
            if x < 0, canGoForward == false { x *= 0.32 }
            if x > 0, canGoBack == false { x *= 0.32 }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                slideX = x
            }
        }
        .onEnded { value in
            if let signal = gesture.dragEnded(translation: value.translation, velocity: value.velocity) {
                onSignal(signal)
                switch signal {
                case .page(let delta):
                    beginSlide(delta: delta, width: container.width)
                case .dismiss:
                    slideX = 0
                    onDismiss()
                default:
                    break
                }
            } else if abs(slideX) > 0.5, gesture.scale <= 1.05 {
                slideTicket += 1
                withAnimation(.smooth(duration: 0.22)) {
                    slideX = 0
                }
            } else {
                gesture.clampOffset(container: container)
            }
        }
    }

    private func beginSlide(delta: Int, width: CGFloat) {
        guard sliding == false else { return }
        let allowed = delta > 0 ? canGoForward : canGoBack
        guard allowed, width > 1 else {
            slideTicket += 1
            withAnimation(.smooth(duration: 0.22)) {
                slideX = 0
            }
            if allowed == false { onSignal(.boundary) }
            else { onPage(delta) }
            return
        }
        slideTicket += 1
        sliding = true
        let ticket = slideTicket
        let target: CGFloat = delta > 0 ? -width : width
        let distance = abs(target - slideX)
        let duration = min(0.34, max(0.18, Double(distance / width) * 0.34))
        withAnimation(.smooth(duration: duration), completionCriteria: .logicallyComplete) {
            slideX = target
        } completion: {
            guard ticket == slideTicket else { return }
            sliding = false
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if let replacement = delta > 0 ? next : previous {
                    pinned = replacement
                    holdBlank = false
                } else {
                    pinned = nil
                    holdBlank = true
                }
                hideNeighbor = delta > 0 ? 1 : -1
                slideX = 0
                gesture.resetForNewItem()
            }
            onPage(delta)
        }
    }

    private func rotate() -> some Gesture {
        makeRotate().onChanged { value in
            gesture.rotateChanged(degrees: value.rotation.degrees)
        }
        .onEnded { _ in
            withAnimation(.spring(duration: 0.3)) {
                gesture.rotateEnded()
            }
        }
    }

    private func tap(count: Int) -> some Gesture {
        makeTap(count: count).onEnded { _ in
            if count == 2 {
                singleTap?.cancel()
                model.togglePlayerFullScreen()
            } else {
                singleTap?.cancel()
                singleTap = Task {
                    try? await Task.sleep(for: .milliseconds(230))
                    guard Task.isCancelled == false else { return }
                    chromeVisible.toggle()
                }
            }
        }
    }

    private func makeMagnify() -> MagnifyGesture {
        if #available(macOS 27, iOS 27, *) {
            return MagnifyGesture(inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return MagnifyGesture()
    }

    private func makeDrag() -> DragGesture {
        if #available(macOS 27, iOS 27, *) {
            return DragGesture(minimumDistance: 8, coordinateSpace: .local, inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return DragGesture(minimumDistance: 8, coordinateSpace: .local)
    }

    private func makeRotate() -> RotateGesture {
        if #available(macOS 27, iOS 27, *) {
            return RotateGesture(inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return RotateGesture()
    }

    private func makeTap(count: Int) -> SpatialTapGesture {
        if #available(macOS 27, iOS 27, *) {
            return SpatialTapGesture(count: count, coordinateSpace: .local, inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return SpatialTapGesture(count: count, coordinateSpace: .local)
    }
}
