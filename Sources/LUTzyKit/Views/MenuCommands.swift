import SwiftUI

// The menu bar. It lives in LUTzyKit rather than beside `@main` so the executable target stays a
// thin entry point.

// MARK: - Which window the menu acts on

extension FocusedValues {
    /// The view model of the LUTzy window in front, published by `ContentView` with
    /// `focusedSceneValue`. `nil` while no LUTzy window is key — the Settings window, say — which
    /// disables every item that needs one.
    @Entry var appViewModel: AppViewModel?
}

// MARK: - Commands

/// LUTzy's menus: File (replacing SwiftUI's default "New" group), View's zoom items, Edit's undo
/// and redo, and the app and Help additions.
///
/// One of two entry points LUTzyKit exposes to the executable (the other is `ContentView`).
///
/// **Every item acts on the front window's view model** (`@FocusedValue`). The menu used to post
/// notifications that every window's view received, so with two windows open ⌘S ran an export
/// in both, ⌘0 zoomed both, and so on. Undo made that untenable: ⌘Z must undo in one window.
public struct LUTzyCommands: Commands {

    @FocusedValue(\.appViewModel) private var viewModel

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { (viewModel ?? AppViewModel.lastActive)?.updates.checkNow() }
        }

        // The default Help item only says "Help isn't available"; point it at the project page.
        CommandGroup(replacing: .help) {
            Button("LUTzy Website") {
                NSWorkspace.shared.open(URL(string: "https://timvanbenschoten.com/code/lutzy")!)
            }
        }

        // The View menu. ⌘0 / ⌘1 / ⌘= / ⌘- are the system-wide zoom conventions (Preview, Safari).
        CommandGroup(before: .toolbar) {
            Button("Zoom to Fit") { viewModel?.zoomToFit() }
                .keyboardShortcut("0")
                .disabled(viewModel == nil)
            Button("Actual Size") { viewModel?.zoomToActualSize() }
                .keyboardShortcut("1")
                .disabled(viewModel == nil)
            Button("Zoom In") { viewModel?.zoomIn() }
                .keyboardShortcut("=")
                .disabled(viewModel == nil)
            Button("Zoom Out") { viewModel?.zoomOut() }
                .keyboardShortcut("-")
                .disabled(viewModel == nil)
            Divider()
        }

        CommandGroup(replacing: .newItem) {
            Button("Open Image...") { viewModel?.openImageDialog() }
                .keyboardShortcut("o")
                .disabled(viewModel == nil)

            Button("Choose LUT Folder...") { viewModel?.chooseLUTFolder() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(viewModel == nil)

            Divider()

            Button("Import from Photos...") { viewModel?.importFromPhotos() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(viewModel == nil)

            Button("Open Source Folder...") { viewModel?.chooseSourceFolder() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(viewModel == nil)

            Button("Refresh Source Folder") { viewModel?.refreshSource() }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(viewModel == nil)

            Divider()

            Button("Derive LUT from JPG…") { viewModel?.presentRecipeExtractor() }
                .keyboardShortcut("d")
                .disabled(viewModel == nil)

            Divider()

            // Disabled while an export runs, as the toolbar's Export All already was: one export
            // at a time (B19). `ExportCoordinator` refuses a second one regardless.
            Button("Export...") { viewModel?.exportDialog() }
                .keyboardShortcut("s")
                .disabled(viewModel == nil || viewModel?.isExporting == true)

            Button("Export All...") { viewModel?.batchExportDialog() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel == nil || viewModel?.isExporting == true)
        }
    }
}
