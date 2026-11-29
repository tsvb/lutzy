import SwiftUI
import AppKit

/// The status line under the preview: messages, plus Export All's progress and the follow-up
/// actions an export offers.
struct StatusBar: View {
    let viewModel: AppViewModel
    @Environment(\.appearsActive) private var appearsActive

    private var export: ExportCoordinator { viewModel.export }

    var body: some View {
        HStack(spacing: 10) {
            if export.isBatchExporting {
                // `batchProgress` was computed for every image and shown nowhere; the status text
                // alone was the only sign a long batch was still alive.
                ProgressView(value: export.batchProgress)
                    .progressViewStyle(.linear)
                    .frame(width: 120)
                    .controlSize(.small)
            }

            Text(viewModel.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if export.isBatchExporting {
                Button("Cancel") { export.cancelBatchExport() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Stop after the image being exported now")
            } else if let last = export.lastExport, last.message == viewModel.statusMessage {
                // Only while the status line still describes this export: the next message takes
                // the button away with it.
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([last.location])
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .opacity(appearsActive ? 1 : 0.6)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .background(.bar)
    }
}
