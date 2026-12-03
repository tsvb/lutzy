import SwiftUI

/// The floating bar at the bottom of the preview: what is applied, and what can be done with the
/// image on screen, in one visible place.
///
/// It exists because the two most basic actions had no visible home. Taking a LUT off meant
/// finding the **None** row above the folders in the sidebar (↑ could not reach it), and there was
/// no way at all to close an image. Everything here is also a key or a menu item; the bar is the
/// version you can see.
///
/// Left to right: the LUT (‹ › step through the library, ✕ takes it off), the comparison (hold
/// Original, or split the view), the zoom, and Close. Every state and label is read from the view
/// model (`lutBarTitle`, `canRemoveLUT`, `zoomBarTitle`, …) because this repo has no view tests —
/// a rule that lives only in this file cannot be asserted.
struct PreviewActionBar: View {
    let viewModel: AppViewModel

    var body: some View {
        // The full bar where it fits; without the zoom group, then with icons only and a shorter
        // LUT name, as the window narrows (the preview column can be 400 pt). Zoom stays reachable by
        // pinch, Z, double-click and the View menu; every icon keeps its `.help`.
        ViewThatFits(in: .horizontal) {
            bar(showsZoom: true, compact: false)
            bar(showsZoom: false, compact: false)
            bar(showsZoom: false, compact: true)
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
    }

    private func bar(showsZoom: Bool, compact: Bool) -> some View {
        HStack(spacing: compact ? 8 : 10) {
            lutGroup(compact: compact)
            divider
            compareGroup(compact: compact)
            if showsZoom {
                divider
                zoomGroup
            }
            divider
            closeButton(compact: compact)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .fixedSize()
        .glassEffect(.regular, in: .capsule)
    }

    private var divider: some View {
        Divider().frame(height: 16)
    }

    // MARK: - LUT

    private func lutGroup(compact: Bool) -> some View {
        HStack(spacing: 6) {
            if !compact {
                SwatchStrip(colors: viewModel.selectedLUT?.swatches ?? CubeLUT.referencePatches)
            }
            Text(viewModel.lutBarTitle)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: compact ? 100 : 180, alignment: .leading)
                .foregroundStyle(viewModel.canRemoveLUT ? .primary : .secondary)
                .help(viewModel.selectedLUT.map { "\($0.name) — \($0.size)³" } ?? viewModel.lutBarTitle)

            Button { viewModel.selectPreviousLUT() } label: {
                Image(systemName: "chevron.left")
            }
            .help("Previous LUT (↑)")
            .disabled(!viewModel.canSelectPreviousLUT)

            Button { viewModel.selectNextLUT() } label: {
                Image(systemName: "chevron.right")
            }
            .help("Next LUT (↓)")
            .disabled(!viewModel.canSelectNextLUT)

            Button { viewModel.removeLUT() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .help("Remove LUT (⌫)")
            .disabled(!viewModel.canRemoveLUT)
        }
    }

    // MARK: - Compare

    private func compareGroup(compact: Bool) -> some View {
        HStack(spacing: 8) {
            OriginalHoldButton(viewModel: viewModel, compact: compact)
                // Side by side already shows the original beside the grade.
                .disabled(!viewModel.isComparisonAvailable || viewModel.isSideBySide)

            Toggle(isOn: Bindable(viewModel).isSideBySide) {
                Image(systemName: "rectangle.split.2x1")
            }
            .toggleStyle(.button)
            .help("Side by side (V)")
            .disabled(!viewModel.isComparisonAvailable)
        }
    }

    // MARK: - Zoom

    private var zoomGroup: some View {
        HStack(spacing: 6) {
            Button { viewModel.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out (⌘−)")

            Button { viewModel.toggleZoom() } label: {
                Text(viewModel.zoomBarTitle)
                    .monospacedDigit()
                    .frame(minWidth: 38)
            }
            .help("Toggle fit and 100% (Z)")

            Button { viewModel.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in (⌘=)")
        }
    }

    // MARK: - Close

    /// A word, not another ✕: two ✕ glyphs side by side is exactly the ambiguity the bar is meant
    /// to remove. This one closes the image (and an open source folder), not the LUT.
    private func closeButton(compact: Bool) -> some View {
        Button { viewModel.closeImage() } label: {
            Label("Close", systemImage: "xmark.square")
        }
        .labelStyle(CompactableLabelStyle(compact: compact))
        .help(viewModel.collection.isActive
              ? "Close the image and the source folder"
              : "Close the image")
    }
}

/// Shows the original while the button is held — the bar's version of holding Space.
///
/// `onPressingChanged` rather than a drag gesture's begin and end: it also reports `false` when a
/// press is canceled — the pointer leaves the button, the window loses key — so the original can
/// never stick on screen. `onDisappear` covers the bar itself going away mid-press.
private struct OriginalHoldButton: View {
    let viewModel: AppViewModel
    var compact = false
    @Environment(\.isEnabled) private var isEnabled
    /// Whether *this* button is showing the original, so letting go of it — or it disappearing —
    /// never cancels a Space hold that is showing it instead.
    @State private var isHolding = false

    var body: some View {
        Label("Original", systemImage: "circle.lefthalf.filled")
            .labelStyle(CompactableLabelStyle(compact: compact))
            .foregroundStyle(isEnabled ? (viewModel.isShowingOriginal ? Color.accentColor : .primary) : .secondary)
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: .infinity, perform: {}, onPressingChanged: { pressing in
                if pressing {
                    guard isEnabled else { return }
                    isHolding = true
                    viewModel.showOriginal(true)
                } else if isHolding {
                    isHolding = false
                    viewModel.showOriginal(false)
                }
            })
            .onDisappear {
                if isHolding {
                    isHolding = false
                    viewModel.showOriginal(false)
                }
            }
            .help("Hold to see the original (Space)")
    }
}

/// Title and icon, or the icon alone in the bar's narrowest layout.
private struct CompactableLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact {
            configuration.icon
        } else {
            HStack(spacing: 4) {
                configuration.icon
                configuration.title
            }
        }
    }
}
