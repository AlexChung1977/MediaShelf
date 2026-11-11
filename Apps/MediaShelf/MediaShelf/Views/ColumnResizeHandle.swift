#if os(macOS)
import AppKit
import SwiftUI

/// A finger-width column divider. The system split divider is too thin to grab on the glass.
struct ColumnResizeHandle: View {
    @Binding var width: Double
    var range: ClosedRange<Double>
    var label: String
    @State private var origin: Double?

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
        }
        .frame(width: 28)
        .contentShape(Rectangle())
        .gesture(resize)
        .onHover { inside in
            if inside {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(width))")
        .accessibilityAdjustableAction { direction in
            let step = 32.0
            switch direction {
            case .increment:
                width = min(range.upperBound, width + step)
            case .decrement:
                width = max(range.lowerBound, width - step)
            default:
                break
            }
        }
    }

    private var resize: some Gesture {
        makeDrag().onChanged { value in
            if origin == nil { origin = width }
            let next = (origin ?? width) + value.translation.width
            width = min(range.upperBound, max(range.lowerBound, next))
        }
        .onEnded { _ in
            origin = nil
        }
    }

    private func makeDrag() -> DragGesture {
        if #available(macOS 27, *) {
            return DragGesture(
                minimumDistance: 1,
                coordinateSpace: .local,
                inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil]
            )
        }
        return DragGesture(minimumDistance: 1, coordinateSpace: .local)
    }
}

/// A finger-width row divider. Dragging up makes the bottom pane taller.
struct RowResizeHandle: View {
    @Binding var height: Double
    var range: ClosedRange<Double>
    var label: String
    @State private var origin: Double?

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
        .frame(height: 28)
        .contentShape(Rectangle())
        .gesture(resize)
        .onHover { inside in
            if inside {
                NSCursor.resizeUpDown.push()
            } else {
                NSCursor.pop()
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(height))")
        .accessibilityAdjustableAction { direction in
            let step = 32.0
            switch direction {
            case .increment:
                height = min(range.upperBound, height + step)
            case .decrement:
                height = max(range.lowerBound, height - step)
            default:
                break
            }
        }
    }

    private var resize: some Gesture {
        makeDrag().onChanged { value in
            if origin == nil { origin = height }
            let next = (origin ?? height) - value.translation.height
            height = min(range.upperBound, max(range.lowerBound, next))
        }
        .onEnded { _ in
            origin = nil
        }
    }

    private func makeDrag() -> DragGesture {
        if #available(macOS 27, *) {
            return DragGesture(
                minimumDistance: 1,
                coordinateSpace: .local,
                inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil]
            )
        }
        return DragGesture(minimumDistance: 1, coordinateSpace: .local)
    }
}
#endif
