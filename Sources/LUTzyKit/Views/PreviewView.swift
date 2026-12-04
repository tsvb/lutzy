import SwiftUI

/// Main image preview area. Supports side-by-side (original vs LUT)
/// and single-image mode. Hold Space to flash original in single mode.
struct PreviewView: View {
    let viewModel: AppViewModel
    @State private var isDropTargeted = false
    /// Whether the pointer is over the preview. The action bar dims while it is not, so it sits
    /// back from the image without ever disappearing.
    @State private var isHovering = false

    /// The preview area in points, measured so the render can match it — see `PreviewViewport`.
    @State private var canvasSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale

    /// Two images share the canvas in the comparison view, one otherwise.
    private var panelCount: Int {
        viewModel.isSideBySide && viewModel.isComparisonAvailable ? 2 : 1
    }

    /// A drag's translation already applied as a pan, so each change applies only the new part.
    @State private var appliedDrag: CGSize = .zero
    /// The magnification a pinch started from; the gesture reports a ratio to it.
    @State private var pinchBase: CGFloat?

    /// One panel's size in points. Gestures are reported to the view model as fractions of it, so
    /// the view model never needs to know about points.
    private var panelSize: CGSize {
        CGSize(width: canvasSize.width / CGFloat(panelCount), height: canvasSize.height)
    }

    private let bgColor = Color(nsColor: NSColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1))

    var body: some View {
        ZStack {
            bgColor

            if viewModel.sourceImage != nil {
                if viewModel.isSideBySide && viewModel.isComparisonAvailable {
                    sideBySideView
                } else {
                    singleView
                }
            } else if viewModel.isLoading {
                ProgressView()
                    .scaleEffect(1.5)
                    .progressViewStyle(.circular)
            } else if let failed = viewModel.failedOpen {
                failedState(failed)
            } else {
                emptyState
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
            }
        }
        .contentShape(Rectangle())
        // Double-click: fit ↔ 100% on the spot clicked, in either panel.
        .onTapGesture(count: 2, coordinateSpace: .local) { location in
            guard viewModel.sourceImage != nil else { return }
            viewModel.toggleZoom(atCanvasFraction: canvasFraction(of: location))
        }
        // Drag to pan, only while zoomed; a fitted image has nowhere to go.
        .gesture(panGesture, including: viewModel.isZoomed ? .all : .subviews)
        .simultaneousGesture(pinchGesture)
        // The action bar. After the tap, pan and pinch gestures, so they cover the image and not
        // the bar — two quick clicks on + must not also toggle the zoom, and a drag that starts on
        // a button must not pan — but before `.onDrop`, so a file dropped on the bar still opens.
        .overlay(alignment: .bottom) {
            if viewModel.sourceImage != nil {
                PreviewActionBar(viewModel: viewModel)
                    .opacity(isHovering ? 1 : 0.7)
                    .animation(.easeInOut(duration: 0.2), value: isHovering)
                    .padding(.bottom, 14)
                    .padding(.horizontal, 12)
            }
        }
        .onHover { isHovering = $0 }
        // Two-finger trackpad scroll (or the mouse wheel) pans too, while zoomed. Behind the
        // content so it never takes a click; see `ScrollPanReader`.
        .background {
            ScrollPanReader { delta in viewModel.scrollPan(by: delta, panelPoints: panelSize) }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
        // `initial: true` so the first layout reports in; after that, a resize, a move to a display
        // with a different scale, or a change of panel count each do.
        .onChange(
            of: PreviewViewport(canvas: canvasSize, displayScale: displayScale, panels: panelCount),
            initial: true
        ) { _, viewport in
            viewModel.setPreviewViewport(viewport)
        }
        // A delegate rather than `dropDestination(for: URL.self)`: Photos drags carry file promises,
        // not URLs, and only the delegate can reach the pasteboard to redeem them (see `ImageDrop`).
        .onDrop(of: ImageDrop.acceptedTypes, delegate: ImageDropDelegate(viewModel: viewModel, isTargeted: $isDropTargeted))
    }

    // MARK: - Gestures

    /// Where `location` falls on its panel, 0…1 per axis from the top-left. In the comparison view
    /// either panel maps to the same image point, since both show the same region.
    private func canvasFraction(of location: CGPoint) -> CGPoint {
        let panel = panelSize
        guard panel.width > 0, panel.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let x = location.x.truncatingRemainder(dividingBy: panel.width)
        return CGPoint(x: x / panel.width, y: location.y / panel.height)
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                let panel = panelSize
                guard panel.width > 0, panel.height > 0 else { return }
                let step = CGSize(width: value.translation.width - appliedDrag.width,
                                  height: value.translation.height - appliedDrag.height)
                appliedDrag = value.translation
                viewModel.panPreview(byCanvasFraction: CGSize(width: step.width / panel.width,
                                                              height: step.height / panel.height))
            }
            .onEnded { _ in appliedDrag = .zero }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard viewModel.sourceImage != nil else { return }
                let base = pinchBase ?? viewModel.displayedMagnification
                pinchBase = base
                viewModel.setZoomMagnification(base * value.magnification)
            }
            .onEnded { _ in pinchBase = nil }
    }

    // MARK: - Zoomed frames

    /// A rendered frame, placed where its pixels belong in the current viewport — see
    /// `PreviewZoom.placement`. While a pan or zoom is rendering, the previous frame moves with the
    /// pointer instead of the image freezing and then jumping.
    private func zoomedImage(_ image: NSImage?, covering rect: CGRect) -> some View {
        GeometryReader { geo in
            if let image {
                let frame = PreviewZoom.placement(of: rect, in: viewModel.zoomViewport, size: geo.size)
                Image(nsImage: image)
                    .resizable()
                    // Past 200%, show pixels as pixels: that is what someone zoomed that far is
                    // inspecting, and smoothing them would hide it.
                    .interpolation(viewModel.displayedMagnification >= 2 ? .none : .high)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
        .clipped()
    }

    /// The zoom level, bottom-left while zoomed. Clicking it returns to fit.
    private var zoomBadge: some View {
        VStack {
            Spacer()
            HStack {
                Button {
                    viewModel.zoomToFit()
                } label: {
                    ComparisonBadge(text: "\(Int((viewModel.displayedMagnification * 100).rounded()))%")
                }
                .buttonStyle(.plain)
                .help("Zoom to fit (⌘0)")
                Spacer()
            }
        }
        .padding(12)
    }

    // MARK: - Side-by-side

    private var sideBySideView: some View {
        GeometryReader { geo in
            HStack(spacing: 2) {
                // Original
                panelView(
                    image: viewModel.originalPreviewNSImage,
                    rect: viewModel.originalPreviewImageRect,
                    label: "Original",
                    labelSide: .leading,
                    width: geo.size.width / 2
                )

                // Divider
                Rectangle()
                    .fill(Color.white.opacity(0.15))
                    .frame(width: 1)

                // LUT applied
                panelView(
                    image: viewModel.previewNSImage,
                    rect: viewModel.previewImageRect,
                    label: viewModel.selectedLUT?.name ?? "Adjusted",
                    labelSide: .trailing,
                    width: geo.size.width / 2
                )
            }
        }
        // No margin while zoomed: the zoom math assumes each panel is half the measured canvas.
        .padding(viewModel.isZoomed ? 0 : 8)
        .overlay { if viewModel.isZoomed { zoomBadge } }
    }

    private func panelView(
        image: NSImage?, rect: CGRect, label: String, labelSide: HorizontalAlignment, width: CGFloat
    ) -> some View {
        ZStack(alignment: labelSide == .leading ? .topLeading : .topTrailing) {
            bgColor

            if viewModel.isZoomed {
                zoomedImage(image, covering: rect)
            } else if let nsImage = image {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: width, maxHeight: .infinity)
                    .animation(.easeInOut(duration: 0.15), value: viewModel.selectedLUT)
            }

            ComparisonBadge(text: label)
                .padding(12)
        }
        .clipped()
    }

    // MARK: - Single image

    private var singleView: some View {
        ZStack {
            if viewModel.isZoomed {
                zoomedImage(viewModel.previewNSImage, covering: viewModel.previewImageRect)
                zoomBadge
            } else if let nsImage = viewModel.previewNSImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(8)
                    .animation(.easeInOut(duration: 0.15), value: viewModel.isShowingOriginal)
                    .animation(.easeInOut(duration: 0.15), value: viewModel.selectedLUT)

                // One glass container so the two badges blend if they ever overlap.
                GlassEffectContainer {
                    VStack {
                        HStack {
                            // Comparison badge
                            if viewModel.isShowingOriginal && viewModel.isComparisonAvailable {
                                ComparisonBadge(text: "Original")
                            }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(20)
                }
            }
        }
    }

    // MARK: - A file that could not be opened

    /// In place of the image before it (B24): which file, and why. With a folder open, ←/→ step on
    /// past it, as the hint says; on its own, Open… is the way on.
    private func failedState(_ failed: AppViewModel.FailedOpen) -> some View {
        ContentUnavailableView {
            Label("Couldn’t open “\(failed.name)”", systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 4) {
                Text(failed.reason)
                if viewModel.collection.isActive {
                    Text("← → to move to another image")
                }
            }
        } actions: {
            if !viewModel.collection.isActive {
                Button("Open…") { viewModel.openImageDialog() }
            }
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Drop an image or folder here", systemImage: "photo.on.rectangle.angled")
        } description: {
            VStack(spacing: 4) {
                Text("⌘O open  \u{2022}  ⌘⇧I import from Photos  \u{2022}  ⌘⌥I source folder")
                Text("↑↓ cycle LUTs  \u{2022}  ⌫ remove LUT  \u{2022}  V side by side  \u{2022}  Space compare original  \u{2022}  Z zoom")
            }
        } actions: {
            Button("Open…") { viewModel.openImageDialog() }
        }
    }

}

/// A Liquid Glass capsule over the image — it reads on any picture and follows the window's tint.
struct ComparisonBadge: View {
    let text: String
    /// Overlays step back with the window, like the system's own chrome does.
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        Text(text)
            .font(.caption)
            .fontWeight(.medium)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(.primary)
            .glassEffect(.regular, in: .capsule)
            .opacity(appearsActive ? 1 : 0.6)
    }
}
