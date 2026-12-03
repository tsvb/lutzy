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

        // Edit ▸ Undo / Redo, per image (Step 11). Replaces the default pair, which went to the
        // responder chain and found nothing. While a text field has typing to take back, the
        // field editor is sent the standard action instead — but only when the item is enabled,
        // which follows the image's history: which view has focus is not something the menu
        // observes. So with no image history, ⌘Z does nothing in a text field either.
        CommandGroup(replacing: .undoRedo) {
            UndoMenuItems(viewModel: viewModel)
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

            ImageMenuItems(viewModel: viewModel)

            Divider()

            Button("Derive LUT from JPG…") { viewModel?.presentRecipeExtractor() }
                .keyboardShortcut("d")
                .disabled(viewModel == nil)

            Divider()

            ExportMenuItems(viewModel: viewModel)
        }
    }
}

// MARK: - Items whose state follows the view model

// The items below are enabled or not according to `@Observable` state that changes while the menu
// is closed — whether there is anything to undo, whether an export is running. They are `View`s
// rather than inline in `LUTzyCommands.body` because a view's body is tracked on the properties it
// reads, which is the guarantee these need; reading the same properties inside a `Commands` body
// is not something to rely on.

/// File ▸ Remove LUT and Close Image — the action bar's two ✕s, for the keyboard and the menu.
///
/// **Close Image has no shortcut on purpose.** ⇧⌘W is AppKit's Close Window once a window has tabs,
/// and LUTzy's second window arrives as a tab. Remove LUT's key is ⌫ on the canvas
/// (`KeyCommandMap`), not a menu equivalent: a plain ⌫ in the menu would take Delete away from
/// every text field.
private struct ImageMenuItems: View {
    let viewModel: AppViewModel?

    var body: some View {
        Divider()

        Button("Remove LUT") { viewModel?.removeLUT() }
            .disabled(viewModel?.canRemoveLUT != true)

        Button("Close Image") { viewModel?.closeImage() }
            .disabled(viewModel?.canCloseImage != true)
    }
}

/// Edit ▸ Undo / Redo, per image (Step 11).
private struct UndoMenuItems: View {
    let viewModel: AppViewModel?

    var body: some View {
        Button("Undo") { undo() }
            .keyboardShortcut("z")
            .disabled(viewModel?.canUndo != true)
        Button("Redo") { redo() }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(viewModel?.canRedo != true)
    }

    /// Whether ⌘Z belongs to a text field's field editor: one is focused **and has typing to take
    /// back**. Focus alone is not enough — a number field keeps focus after Return commits its
    /// value, and ⌘Z there must reach the image, whose history recorded that commit.
    private var isEditingText: Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return editor.undoManager?.canUndo == true
    }
    private var isRedoingText: Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return editor.undoManager?.canRedo == true
    }

    private func undo() {
        if isEditingText {
            NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
        } else {
            viewModel?.undo()
        }
    }

    private func redo() {
        if isRedoingText {
            NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
        } else {
            viewModel?.redo()
        }
    }
}

/// File ▸ Export / Export All. Disabled while an export runs, as the toolbar's Export All already
/// was: one export at a time (B19). `ExportCoordinator` refuses a second one regardless.
private struct ExportMenuItems: View {
    let viewModel: AppViewModel?

    private var isUnavailable: Bool { viewModel == nil || viewModel?.isExporting == true }

    var body: some View {
        Button("Export...") { viewModel?.exportDialog() }
            .keyboardShortcut("s")
            .disabled(isUnavailable)

        Button("Export All...") { viewModel?.batchExportDialog() }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(isUnavailable)
    }
}
