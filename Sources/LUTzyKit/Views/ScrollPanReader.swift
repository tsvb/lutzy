import SwiftUI
import AppKit

/// Reports two-finger trackpad scrolls (and mouse-wheel scrolls) over the view it backs as pan
/// deltas, so a zoomed preview pans the way Preview's does.
///
/// SwiftUI has no scroll-wheel input outside a `ScrollView`, so this is AppKit — and a local event
/// monitor scoped to this view's frame rather than an `NSView` overriding `scrollWheel(with:)`. To
/// be sent the scroll such a view would have to win hit-testing, and sitting over the preview it
/// would then also win the clicks, drags and pinches that `PreviewView`'s own gestures need. This
/// view never takes a hit; it only supplies the frame the monitor checks against.
struct ScrollPanReader: NSViewRepresentable {
    /// Called with each scroll's delta in points, signed so the picture follows the fingers.
    /// Returns whether it used the scroll; one it declines carries on to wherever it was going.
    var onScroll: @MainActor (CGSize) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        return view
    }

    /// Replaced every update: the closure captures the panel geometry it clamps against.
    func updateNSView(_ view: MonitorView, context: Context) {
        view.onScroll = onScroll
    }

    /// Explicit teardown, because `deinit` is nonisolated and cannot reach the monitor handle.
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    /// The pan a scroll event asks for, in points.
    ///
    /// A trackpad reports precise deltas in points already. A notched mouse wheel reports lines,
    /// which are scaled up so one notch moves the picture a visible amount. AppKit has already
    /// applied the natural-scrolling preference, and turned Shift-wheel into a horizontal delta.
    static func panDelta(for event: NSEvent) -> CGSize {
        let pointsPerUnit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
        return CGSize(width: event.scrollingDeltaX * pointsPerUnit,
                      height: event.scrollingDeltaY * pointsPerUnit)
    }

    final class MonitorView: NSView {
        var onScroll: (@MainActor (CGSize) -> Bool)?
        private var monitor: Any?

        /// Never the target of a click, drag or pinch: those belong to the SwiftUI view on top.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopMonitoring() } else { startMonitoring() }
        }

        private func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                // `nil` swallows the event; a scroll this view did not use is passed along untouched.
                guard let self, self.consume(event) else { return event }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// A scroll in this view's window, inside its frame. Momentum events after the fingers lift
        /// arrive here too, which is what gives the pan its glide.
        private func consume(_ event: NSEvent) -> Bool {
            guard let onScroll, let window, event.window === window,
                  bounds.contains(convert(event.locationInWindow, from: nil))
            else { return false }
            return onScroll(ScrollPanReader.panDelta(for: event))
        }
    }
}
