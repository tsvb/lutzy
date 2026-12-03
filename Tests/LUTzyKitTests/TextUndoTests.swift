import XCTest
import AppKit
import Observation
import Synchronization
@testable import LUTzyKit

/// ⌘Z in a text field no longer needs image history (B26). Edit ▸ Undo was enabled by the image's
/// `canUndo` alone, so with nothing to undo on the image, typing in the search field could not be
/// undone either. The menu items themselves cannot be driven headless; what they are built from can.
@MainActor
final class TextUndoTests: XCTestCase {

    // MARK: - Whose ⌘Z it is

    func testTypingToTakeBackOwnsTheShortcutEvenWithoutImageHistory() {
        XCTAssertEqual(UndoTarget.resolve(textCanUndo: true, imageCanUndo: false), .text,
                       "the case B26 recorded: the item must be enabled, and go to the field")
        XCTAssertEqual(UndoTarget.resolve(textCanUndo: true, imageCanUndo: true), .text)
    }

    /// A number field keeps focus after Return commits its value, with nothing typed left to undo.
    /// ⌘Z then belongs to the image, whose history recorded the commit.
    func testAFocusedFieldWithNothingTypedLeavesTheShortcutToTheImage() {
        XCTAssertEqual(UndoTarget.resolve(textCanUndo: false, imageCanUndo: true), .image)
    }

    func testWithNothingAnywhereTheItemIsDisabled() {
        XCTAssertEqual(UndoTarget.resolve(textCanUndo: false, imageCanUndo: false), .none)
    }

    // MARK: - Reading the field editor

    /// A text view in a window, holding one undoable change in that window's undo manager —
    /// which is where a field editor's typing goes.
    private func editorWithTyping() throws -> (NSTextView, UndoManager, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let editor = NSTextView(frame: window.contentLayoutRect)
        editor.allowsUndo = true  // as a field editor has
        window.contentView = editor
        let manager = try XCTUnwrap(editor.undoManager, "a text view in a window has an undo manager")
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        // Undoing it registers the redo, as taking back real typing does.
        manager.registerUndo(withTarget: editor) { target in
            target.undoManager?.registerUndo(withTarget: target) { _ in }
        }
        manager.endUndoGrouping()
        return (editor, manager, window)
    }

    func testAvailabilityReadsTheTextViewsUndoManager() throws {
        let (editor, manager, window) = try editorWithTyping()
        defer { window.close() }
        XCTAssertTrue(TextUndoState.availability(of: editor) == (true, false))
        manager.undo()
        XCTAssertTrue(TextUndoState.availability(of: editor) == (false, true))
    }

    /// The canvas, a slider, a button: nothing typed to take back, whatever the window's undo
    /// manager holds.
    func testAResponderThatIsNotATextViewHasNoTyping() throws {
        let (_, _, window) = try editorWithTyping()
        defer { window.close() }
        XCTAssertTrue(TextUndoState.availability(of: window) == (false, false))
        XCTAssertTrue(TextUndoState.availability(of: NSSlider()) == (false, false))
        XCTAssertTrue(TextUndoState.availability(of: nil) == (false, false))
    }

    // MARK: - Keeping the menu current

    /// The state follows the field editor after each event: AppKit posts
    /// `NSApplication.didUpdateNotification` at the end of every pass of the event loop.
    func testTheStateRefreshesAfterEachEvent() throws {
        let (editor, manager, window) = try editorWithTyping()
        defer { window.close() }
        let focus = Focus()
        let state = TextUndoState(responder: { focus.responder })
        XCTAssertFalse(state.canUndo)

        focus.responder = editor
        NotificationCenter.default.post(name: NSApplication.didUpdateNotification, object: NSApp)
        XCTAssertTrue(state.canUndo, "typing to take back, once an event has gone by")
        XCTAssertFalse(state.canRedo)

        manager.undo()
        NotificationCenter.default.post(name: NSApplication.didUpdateNotification, object: NSApp)
        XCTAssertFalse(state.canUndo)
        XCTAssertTrue(state.canRedo)

        focus.responder = nil  // focus leaves the field
        NotificationCenter.default.post(name: NSApplication.didUpdateNotification, object: NSApp)
        XCTAssertFalse(state.canRedo)
    }

    /// The refresh runs after *every* event, so it must not touch the observed values unless they
    /// change — otherwise every mouse move invalidates the menu that reads them.
    func testARefreshThatChangesNothingDoesNotInvalidateTheMenu() throws {
        let (editor, _, window) = try editorWithTyping()
        defer { window.close() }
        let state = TextUndoState(responder: { editor })
        state.refresh()
        XCTAssertTrue(state.canUndo)

        let invalidated = LockedFlag()
        withObservationTracking {
            _ = state.canUndo
            _ = state.canRedo
        } onChange: {
            invalidated.set()
        }
        state.refresh()
        XCTAssertFalse(invalidated.value, "nothing changed, so nothing observing it should hear")
    }
}

/// Where focus is, for a test to move.
@MainActor
private final class Focus {
    var responder: NSResponder?
}

/// A flag `onChange` (a `@Sendable` closure) can set.
private final class LockedFlag: Sendable {
    private let storage = Mutex(false)
    func set() { storage.withLock { $0 = true } }
    var value: Bool { storage.withLock { $0 } }
}
