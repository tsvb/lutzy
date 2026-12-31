import SwiftUI

/// The source browser beside the preview, with a divider to drag between them.
///
/// Not an `HSplitView`, and it asks the window for no minimum size: either one crashed the app when the
/// inspector opened (B31). AppKit lays a window out in passes and throws when they do not settle.
/// - An `HSplitView` in the detail column of a `NavigationSplitView` with an `.inspector` reported a
///   larger minimum size on every pass. Containing it in a `GeometryReader` did not help.
/// - Minimum widths that come to more than the window did not settle either. The sidebar, browser,
///   preview and inspector asked for 1040 pt; the window goes down to 800.
///
/// The `GeometryReader` keeps the second one fixed: it takes the size it is given, so a minimum put on
/// the browser or the preview cannot reach the window.
struct SourceSplitView<Browser: View, Main: View>: View {
    let showsBrowser: Bool
    @ViewBuilder let browser: Browser
    @ViewBuilder let main: Main

    /// The width last dragged to. What is shown may be less; see `SourceSplit.browserWidth`.
    @State private var width = SourceSplit.widths.lowerBound
    /// The width shown when the drag began. The gesture reports its distance from there.
    @State private var widthAtDragStart: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let shown = SourceSplit.browserWidth(width, in: proxy.size.width)
            HStack(spacing: 0) {
                if showsBrowser {
                    browser.frame(width: shown)
                    divider(shown: shown, total: proxy.size.width)
                }
                main.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func divider(shown: CGFloat, total: CGFloat) -> some View {
        Divider()
            // A line is too thin to grab, so the part that takes the drag is wider than the one drawn.
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(.rect)
                    .pointerStyle(.columnResize)
                    // Global, because the divider moves under the pointer as it is dragged.
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = widthAtDragStart ?? shown
                                widthAtDragStart = start
                                width = SourceSplit.browserWidth(start + value.translation.width, in: total)
                            }
                            .onEnded { _ in widthAtDragStart = nil }
                    )
            }
            // Above the preview, which would otherwise cover half of that.
            .zIndex(1)
            .accessibilityElement()
            .accessibilityLabel("Source browser width")
            .accessibilityValue("\(Int(shown)) points")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 20 : -20
                width = SourceSplit.browserWidth(shown + step, in: total)
            }
    }
}

/// How wide the source browser is. Apart from the view so it can be tested.
enum SourceSplit {
    /// It opens at the narrowest.
    static let widths: ClosedRange<CGFloat> = 200...360
    /// What the preview keeps while there is room for it: its action bar needs about this much.
    static let previewWidth: CGFloat = 400

    /// The width to show the browser at when `proposed` is asked for and the two share `total`. The
    /// browser gives way first, down to its minimum; after that the preview takes what is left.
    static func browserWidth(_ proposed: CGFloat, in total: CGFloat) -> CGFloat {
        let widest = min(widths.upperBound, total - previewWidth)
        return max(widths.lowerBound, min(proposed, widest))
    }
}
