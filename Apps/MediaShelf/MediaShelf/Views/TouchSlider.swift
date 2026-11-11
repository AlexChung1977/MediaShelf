import SwiftUI

/// A 36pt-tall slider whose drag includes direct touch, so a finger can move it
/// without the gesture falling through to a parent page or window drag.
struct TouchSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var tint: Color = .primary
    var label: String
    var valueText: String?
    var onEditingChanged: ((Bool) -> Void)?

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let span = range.upperBound - range.lowerBound
            let fraction = span > 0 ? (value - range.lowerBound) / span : 0
            let clamped = min(max(fraction, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(tint.opacity(0.28))
                    .frame(height: 4)
                Capsule()
                    .fill(tint)
                    .frame(width: max(4, width * clamped), height: 4)
                Circle()
                    .fill(tint)
                    .frame(width: 18, height: 18)
                    .offset(x: min(max(0, width * clamped - 9), width - 18))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(drag(width: width, span: span))
        }
        .frame(height: 36)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(valueText ?? "\(Int(value.rounded()))")
        .accessibilityAdjustableAction { direction in
            let step = max((range.upperBound - range.lowerBound) / 20, 0.1)
            switch direction {
            case .increment:
                value = min(range.upperBound, value + step)
            case .decrement:
                value = max(range.lowerBound, value - step)
            default:
                break
            }
        }
    }

    private func drag(width: CGFloat, span: Double) -> some Gesture {
        makeDrag().onChanged { sample in
            onEditingChanged?(true)
            let x = min(max(0, sample.location.x), width)
            value = range.lowerBound + span * Double(x / width)
        }
        .onEnded { _ in
            onEditingChanged?(false)
        }
    }

    private func makeDrag() -> DragGesture {
        if #available(macOS 27, iOS 27, *) {
            return DragGesture(
                minimumDistance: 0,
                coordinateSpace: .local,
                inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil]
            )
        }
        return DragGesture(minimumDistance: 0, coordinateSpace: .local)
    }
}
