import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Two fingers tapping together. On a Mac trackpad that arrives as a secondary click.
struct TwoFingerTap: ViewModifier {
    var action: () -> Void

    func body(content: Content) -> some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            content
                .gesture(DirectTwoFingerTap(action: action))
                .gesture(SecondaryClickTap(action: action))
        } else {
            content
        }
        #else
        if #available(iOS 18, *) {
            content.gesture(DirectTwoFingerTap(action: action))
        } else {
            content
        }
        #endif
    }
}

#if os(macOS)
@available(macOS 26, *)
private struct DirectTwoFingerTap: NSGestureRecognizerRepresentable {
    var action: () -> Void

    func makeNSGestureRecognizer(context: Context) -> NSClickGestureRecognizer {
        let recognizer = NSClickGestureRecognizer()
        recognizer.buttonMask = 0
        recognizer.numberOfTouchesRequired = 2
        recognizer.allowedTouchTypes = [.direct]
        return recognizer
    }

    func handleNSGestureRecognizerAction(_ recognizer: NSClickGestureRecognizer, context: Context) {
        guard recognizer.state == .ended else { return }
        // A plain primary click must stay a single tap that opens the menu.
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp:
            return
        default:
            action()
        }
    }
}

@available(macOS 26, *)
private struct SecondaryClickTap: NSGestureRecognizerRepresentable {
    var action: () -> Void

    func makeNSGestureRecognizer(context: Context) -> NSClickGestureRecognizer {
        let recognizer = NSClickGestureRecognizer()
        recognizer.buttonMask = 0x2
        return recognizer
    }

    func handleNSGestureRecognizerAction(_ recognizer: NSClickGestureRecognizer, context: Context) {
        if recognizer.state == .ended { action() }
    }
}
#else
@available(iOS 18, *)
private struct DirectTwoFingerTap: UIGestureRecognizerRepresentable {
    var action: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
        let recognizer = UITapGestureRecognizer()
        recognizer.numberOfTouchesRequired = 2
        recognizer.cancelsTouchesInView = false
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
        if recognizer.state == .ended { action() }
    }
}
#endif
