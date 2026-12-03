import AppKit
import Observation

/// Whose history Edit ▸ Undo (or Redo) takes back.
enum UndoTarget: Equatable, Sendable {
    /// The focused text field's typing, through the field editor's own `undo:`.
    case text
    /// The image's edit history (`AppViewModel.undo()`).
    case image
    /// Nothing: the menu item is disabled.
    case none

    /// **Typing first, then the image.** A field with typing to take back owns ⌘Z; focus alone does
    /// not. A number field keeps focus after Return commits its value, and ⌘Z there has to reach the
    /// image, whose history recorded that commit (B26's Medium fix). With nothing typed and no image
    /// history, nothing is enabled.
    static func resolve(textCanUndo: Bool, imageCanUndo: Bool) -> UndoTarget {
        if textCanUndo { return .text }
        return imageCanUndo ? .image : .none
    }
}

/// Whether the focused text field has typing to undo or redo, as something the menu can observe.
///
/// Edit ▸ Undo is enabled by SwiftUI state, and which view has focus — let alone what its field
/// editor's undo manager holds — is not SwiftUI state. So the item followed the image's history
/// alone, and with nothing to undo on the image it was disabled, taking ⌘Z away from typing in the
/// search field too (B26). This mirrors the field editor's state into an `@Observable` value.
///
/// **Refreshed after every event**, on `NSApplication.didUpdateNotification`, which AppKit posts at
/// the end of each pass of the event loop. Narrower triggers — undo-manager notifications, focus
/// changes — each miss a case: the first character typed, Return committing while focus stays, the
/// key window changing to a sheet or Settings. The check is two property reads, and setting a value
/// it already holds notifies nobody, so the menu is not invalidated on every event.
///
/// App-wide rather than per window, like the menu bar it serves: it reads the key window.
@Observable
@MainActor
final class TextUndoState {
    static let shared = TextUndoState()

    private(set) var canUndo = false
    private(set) var canRedo = false

    @ObservationIgnored private let responder: @MainActor () -> NSResponder?

    /// - Parameter responder: where focus is. The key window's first responder in the app; a test
    ///   passes its own, since there is no key window under XCTest.
    ///
    /// The observer is never removed. `shared` lives as long as the app, and an instance a test
    /// makes holds itself weakly, so its observer outlives it doing nothing.
    init(responder: @escaping @MainActor () -> NSResponder? = { NSApp.keyWindow?.firstResponder }) {
        self.responder = responder
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        // Plain assignments: `@Observable` does not notify when a value is set to what it already
        // holds, so an event that changes nothing leaves the menu alone
        // (`TextUndoTests.testARefreshThatChangesNothingDoesNotInvalidateTheMenu`).
        (canUndo, canRedo) = Self.availability(of: responder())
    }

    /// What a responder's undo manager holds, if the responder is a text view — a field editor, for
    /// a focused `TextField`. Anything else has no typing to take back.
    static func availability(of responder: NSResponder?) -> (canUndo: Bool, canRedo: Bool) {
        guard let editor = responder as? NSTextView, let manager = editor.undoManager else {
            return (false, false)
        }
        return (manager.canUndo, manager.canRedo)
    }
}
