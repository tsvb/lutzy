import SwiftUI

// The File menu and the notifications it posts. These live in LUTzyKit rather
// than beside `@main` so the executable target stays a thin entry point (and so
// the menu can be exercised from tests).

// MARK: - Commands

/// LUTzy's File menu, replacing SwiftUI's default "New" group.
///
/// One of two entry points LUTzyKit exposes to the executable (the other is
/// `ContentView`). Each item posts a notification that `MenuCommandReceivers`
/// picks up on the view side — the menu bar is outside the view hierarchy, so
/// it can't reach the view model directly.
public struct LUTzyCommands: Commands {

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { post(.checkForUpdates) }
        }

        // The default Help item only says "Help isn't available"; point it at the project page.
        CommandGroup(replacing: .help) {
            Button("LUTzy Website") {
                NSWorkspace.shared.open(URL(string: "https://timvanbenschoten.com/code/lutzy")!)
            }
        }

        // The View menu. ⌘0 / ⌘1 / ⌘= / ⌘- are the system-wide zoom conventions (Preview, Safari).
        CommandGroup(before: .toolbar) {
            Button("Zoom to Fit") { post(.zoomToFit) }
                .keyboardShortcut("0")
            Button("Actual Size") { post(.zoomToActualSize) }
                .keyboardShortcut("1")
            Button("Zoom In") { post(.zoomIn) }
                .keyboardShortcut("=")
            Button("Zoom Out") { post(.zoomOut) }
                .keyboardShortcut("-")
            Divider()
        }

        CommandGroup(replacing: .newItem) {
            Button("Open Image...") { post(.openImage) }
                .keyboardShortcut("o")

            Button("Choose LUT Folder...") { post(.chooseLUTFolder) }
                .keyboardShortcut("l", modifiers: [.command, .shift])

            Divider()

            Button("Import from Photos...") { post(.importFromPhotos) }
                .keyboardShortcut("i", modifiers: [.command, .shift])

            Button("Open Source Folder...") { post(.openSourceFolder) }
                .keyboardShortcut("i", modifiers: [.command, .option])

            Button("Refresh Source Folder") { post(.refreshSourceFolder) }
                .keyboardShortcut("r", modifiers: [.command])

            Divider()

            Button("Derive LUT from JPG…") { post(.deriveRecipe) }
                .keyboardShortcut("d")

            Divider()

            Button("Export...") { post(.exportImage) }
                .keyboardShortcut("s")

            Button("Export All...") { post(.exportAll) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
        }
    }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }
}

// MARK: - Receivers

/// Bridges the menu's notifications back to the view model.
struct MenuCommandReceivers: ViewModifier {
    let viewModel: AppViewModel

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .openImage)) { _ in
                viewModel.openImageDialog()
            }
            .onReceive(NotificationCenter.default.publisher(for: .exportImage)) { _ in
                viewModel.exportDialog()
            }
            .onReceive(NotificationCenter.default.publisher(for: .exportAll)) { _ in
                viewModel.batchExportDialog()
            }
            .onReceive(NotificationCenter.default.publisher(for: .chooseLUTFolder)) { _ in
                viewModel.chooseLUTFolder()
            }
            .onReceive(NotificationCenter.default.publisher(for: .importFromPhotos)) { _ in
                viewModel.importFromPhotos()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSourceFolder)) { _ in
                viewModel.chooseSourceFolder()
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshSourceFolder)) { _ in
                viewModel.refreshSource()
            }
            .onReceive(NotificationCenter.default.publisher(for: .deriveRecipe)) { _ in
                viewModel.presentRecipeExtractor()
            }
            .onReceive(NotificationCenter.default.publisher(for: .checkForUpdates)) { _ in
                viewModel.updates.checkNow()
            }
            .onReceive(NotificationCenter.default.publisher(for: .zoomToFit)) { _ in
                viewModel.zoomToFit()
            }
            .onReceive(NotificationCenter.default.publisher(for: .zoomToActualSize)) { _ in
                viewModel.zoomToActualSize()
            }
            .onReceive(NotificationCenter.default.publisher(for: .zoomIn)) { _ in
                viewModel.zoomIn()
            }
            .onReceive(NotificationCenter.default.publisher(for: .zoomOut)) { _ in
                viewModel.zoomOut()
            }
    }
}

// MARK: - Notification names

extension Notification.Name {
    static let openImage = Notification.Name("LUTzy.openImage")
    static let exportImage = Notification.Name("LUTzy.exportImage")
    static let exportAll = Notification.Name("LUTzy.exportAll")
    static let chooseLUTFolder = Notification.Name("LUTzy.chooseLUTFolder")
    static let importFromPhotos = Notification.Name("LUTzy.importFromPhotos")
    static let openSourceFolder = Notification.Name("LUTzy.openSourceFolder")
    static let refreshSourceFolder = Notification.Name("LUTzy.refreshSourceFolder")
    static let deriveRecipe = Notification.Name("LUTzy.deriveRecipe")
    static let checkForUpdates = Notification.Name("LUTzy.checkForUpdates")
    static let zoomToFit = Notification.Name("LUTzy.zoomToFit")
    static let zoomToActualSize = Notification.Name("LUTzy.zoomToActualSize")
    static let zoomIn = Notification.Name("LUTzy.zoomIn")
    static let zoomOut = Notification.Name("LUTzy.zoomOut")
}
