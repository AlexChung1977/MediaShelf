import SwiftUI
import MediaShelfCore

struct PhotoCanvas: View {
    let data: Data
    var extendedRange: Bool
    @Binding var headroom: CGFloat
    @Binding var chromeVisible: Bool
    var onPage: (Int) -> Void
    var onDismiss: () -> Void
    var onSignal: (PhotoGestureState.Signal) -> Void

    @State private var gesture = PhotoGestureState()
    @State private var image: CGImage?
    @State private var singleTap: Task<Void, Never>?
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let image {
                    EDRStillView(image: image, headroom: $headroom)
                        .scaleEffect(gesture.scale)
                        .offset(gesture.offset)
                        .rotationEffect(.degrees(gesture.rotationDegrees))
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(magnify(in: geo.size))
            .simultaneousGesture(drag(in: geo.size))
            .simultaneousGesture(rotate())
            .simultaneousGesture(tap(count: 1))
            .simultaneousGesture(tap(count: 2))
        }
        .task(id: "\(data.count)-\(extendedRange && headroom > 1.02)") {
            let edge = 8192
            let useHDR = extendedRange && headroom > 1.02
            image = MediaImaging.displayImage(from: data, maxPixelEdge: edge, extendedRange: useHDR)
        }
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
        makeDrag().onChanged { value in
            gesture.dragChanged(translation: value.translation)
        }
        .onEnded { value in
            if let signal = gesture.dragEnded(translation: value.translation, velocity: value.velocity) {
                onSignal(signal)
                switch signal {
                case .page(let delta):
                    gesture.resetForNewItem()
                    onPage(delta)
                case .dismiss:
                    onDismiss()
                default:
                    break
                }
            } else {
                gesture.clampOffset(container: container)
            }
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
