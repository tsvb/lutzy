import SwiftUI

/// Main image preview area. Supports side-by-side (original vs LUT)
/// and single-image mode. Hold Space to flash original in single mode.
struct PreviewView: View {
    let viewModel: AppViewModel
    @State private var isDropTargeted = false

    /// The preview area in points, measured so the render can match it — see `PreviewViewport`.
    @State private var canvasSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale

    /// Two images share the canvas in the comparison view, one otherwise.
    private var panelCount: Int {
        viewModel.isSideBySide && viewModel.isComparisonAvailable ? 2 : 1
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

    // MARK: - Side-by-side

    private var sideBySideView: some View {
        GeometryReader { geo in
            HStack(spacing: 2) {
                // Original
                panelView(
                    image: viewModel.originalPreviewNSImage,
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
                    label: viewModel.selectedLUT?.name ?? "Adjusted",
                    labelSide: .trailing,
                    width: geo.size.width / 2
                )
            }
        }
        .padding(8)
    }

    private func panelView(image: NSImage?, label: String, labelSide: HorizontalAlignment, width: CGFloat) -> some View {
        ZStack(alignment: labelSide == .leading ? .topLeading : .topTrailing) {
            bgColor

            if let nsImage = image {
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
            if let nsImage = viewModel.previewNSImage {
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

    // MARK: - Empty state

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Drop an image or folder here", systemImage: "photo.on.rectangle.angled")
        } description: {
            VStack(spacing: 4) {
                Text("⌘O open  \u{2022}  ⌘⇧I import from Photos  \u{2022}  ⌘⌥I source folder")
                Text("↑↓ cycle LUTs  \u{2022}  V side by side  \u{2022}  Space compare original")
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
