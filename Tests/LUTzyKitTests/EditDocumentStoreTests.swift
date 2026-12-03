import XCTest
@testable import LUTzyKit

/// Phase 2 Step 11's per-image store, as a pure value: no view model, engine or image.
final class EditDocumentStoreTests: XCTestCase {

    private let a = ImageKey.file("/photos/a.dng")
    private let b = ImageKey.file("/photos/b.dng")

    private func document(
        exposure: Double = 0, vibrance: Double = 0, lut: String? = nil, intensity: Double = 1,
        developExposure: Double? = nil
    ) -> EditDocument {
        var adjustments: [AdjustmentNode] = []
        adjustments = AdjustmentControl.exposure.setting(exposure, in: adjustments)
        adjustments = AdjustmentControl.vibrance.setting(vibrance, in: adjustments)
        var develop = RAWDevelopSettings.neutral
        develop.exposure = developExposure
        return EditDocument(
            rawDevelop: develop, adjustments: adjustments,
            lut: LUTSettings(lutID: lut.map { LUTID(raw: $0) }, intensity: intensity)
        )
    }

    /// **The reason undo is field by field.** The look is shared across images and undo is per
    /// image, so by the time a step is undone another image may have changed a different part of
    /// the look. Undoing must take back what *this* step moved and nothing else.
    func testUndoTakesBackOnlyWhatItsStepChanged() {
        var store = EditDocumentStore()
        let start = document()
        let afterA = document(exposure: 1)
        store.record(EditChange(before: start, after: afterA), for: a)

        // On image B, vibrance moves; the shared look now carries both.
        let current = document(exposure: 1, vibrance: 0.4)

        let undone = store.undo(current, for: a)
        XCTAssertEqual(undone, document(exposure: 0, vibrance: 0.4),
                       "undoing A's exposure change must leave B's vibrance change alone")
    }

    /// The same for the LUT: its ID and its intensity are separate fields.
    func testTheLUTAndItsIntensityAreUndoneSeparately() {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(lut: "warm")), for: a)
        let current = document(lut: "warm", intensity: 0.5)   // intensity moved since, elsewhere

        XCTAssertEqual(store.undo(current, for: a), document(lut: nil, intensity: 0.5))
    }

    func testRedoMakesTheStepAgain() throws {
        var store = EditDocumentStore()
        let before = document()
        let after = document(exposure: 1, lut: "warm", developExposure: 0.5)
        store.record(EditChange(before: before, after: after), for: a)

        let undone = try XCTUnwrap(store.undo(after, for: a))
        XCTAssertEqual(undone, before)
        XCTAssertTrue(store.canRedo(a))
        XCTAssertEqual(store.redo(undone, for: a), after)
        XCTAssertFalse(store.canRedo(a))
        XCTAssertTrue(store.canUndo(a))
    }

    func testANewChangeClearsRedo() {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(exposure: 1)), for: a)
        _ = store.undo(document(exposure: 1), for: a)
        XCTAssertTrue(store.canRedo(a))

        store.record(EditChange(before: document(), after: document(vibrance: 0.2)), for: a)
        XCTAssertFalse(store.canRedo(a))
    }

    /// **A drag that ends where it started gives Redo back** (B26). Its first tick cleared Redo,
    /// and `finishStep` then dropped the step as moving nothing — so the user lost their redo
    /// history to an edit that never happened. Mid-drag Redo is still unavailable, as it should be
    /// while the drag is a real change; it returns only once the drag is over and came to nothing.
    func testADragThatEndsWhereItStartedKeepsRedo() throws {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(exposure: 1)), for: a)
        let undone = try XCTUnwrap(store.undo(document(exposure: 1), for: a))
        XCTAssertTrue(store.canRedo(a))

        store.record(EditChange(before: undone, after: document(vibrance: 0.4)), for: a)
        XCTAssertFalse(store.canRedo(a), "mid-drag, the drag is a change and Redo is gone")
        store.record(EditChange(before: document(vibrance: 0.4), after: undone),
                     for: a, extendingLast: true)
        store.finishStep(for: a)

        XCTAssertTrue(store.canRedo(a), "the drag came to nothing, so Redo must come back")
        XCTAssertFalse(store.canUndo(a))
        XCTAssertEqual(store.redo(undone, for: a), document(exposure: 1))
    }

    /// And a drag that does end somewhere else still clears Redo — for good, so a later round-trip
    /// drag cannot bring the old redo history back.
    func testADragThatMovesSomethingStillClearsRedo() throws {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(exposure: 1)), for: a)
        let undone = try XCTUnwrap(store.undo(document(exposure: 1), for: a))

        store.record(EditChange(before: undone, after: document(vibrance: 0.4)), for: a)
        store.finishStep(for: a)
        XCTAssertFalse(store.canRedo(a))

        store.record(EditChange(before: document(vibrance: 0.4), after: document(vibrance: 0.6)), for: a)
        store.record(EditChange(before: document(vibrance: 0.6), after: document(vibrance: 0.4)),
                     for: a, extendingLast: true)
        store.finishStep(for: a)
        XCTAssertFalse(store.canRedo(a), "an older step's redo history must not resurface")
        XCTAssertTrue(store.canUndo(a))
    }

    /// A fold is a change too. When a drag's first tick moves nothing it opens no step, and the
    /// next tick folds into whatever step came before — which must still clear Redo, as the old
    /// clear-on-every-record did.
    func testAFoldIntoAnEarlierStepStillClearsRedo() throws {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(vibrance: 0.2)), for: a)
        store.record(EditChange(before: document(vibrance: 0.2), after: document(exposure: 1, vibrance: 0.2)),
                     for: a)
        _ = store.undo(document(exposure: 1, vibrance: 0.2), for: a)
        XCTAssertTrue(store.canRedo(a))

        store.record(EditChange(before: document(vibrance: 0.2), after: document(vibrance: 0.2)), for: a)
        store.record(EditChange(before: document(vibrance: 0.2), after: document(vibrance: 0.5)),
                     for: a, extendingLast: true)
        XCTAssertFalse(store.canRedo(a), "a folded change is still a change")
    }

    /// A change that moves nothing leaves Redo alone — an option-click reset of a control already
    /// at its default, say.
    func testANoOpChangeLeavesRedoAlone() throws {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(exposure: 1)), for: a)
        let undone = try XCTUnwrap(store.undo(document(exposure: 1), for: a))

        store.record(EditChange(before: undone, after: undone), for: a)
        XCTAssertTrue(store.canRedo(a))
    }

    /// Per image: one image's history is invisible from another.
    func testHistoryIsPerImage() {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(exposure: 1)), for: a)

        XCTAssertTrue(store.canUndo(a))
        XCTAssertFalse(store.canUndo(b))
        XCTAssertNil(store.undo(document(exposure: 1), for: b))
        XCTAssertTrue(store.canUndo(a), "a failed undo on B must not touch A's history")
    }

    /// A drag is many changes and one step, keeping the first `before`; a drag that ends where it
    /// started leaves no step at all.
    func testADragIsOneStepAndARoundTripIsNone() {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(), after: document(exposure: 0.2)), for: a)
        store.record(EditChange(before: document(exposure: 0.2), after: document(exposure: 0.6)),
                     for: a, extendingLast: true)
        store.record(EditChange(before: document(exposure: 0.6), after: document(exposure: 0.9)),
                     for: a, extendingLast: true)

        XCTAssertEqual(store.undo(document(exposure: 0.9), for: a), document())
        XCTAssertFalse(store.canUndo(a), "the drag was one step")

        var roundTrip = EditDocumentStore()
        roundTrip.record(EditChange(before: document(), after: document(exposure: 0.5)), for: a)
        roundTrip.record(EditChange(before: document(exposure: 0.5), after: document()),
                         for: a, extendingLast: true)
        roundTrip.finishStep(for: a)
        XCTAssertFalse(roundTrip.canUndo(a), "a drag that ended where it started is not a step")
    }

    /// **A drag that passes back through its start, then carries on, is still one step — and the
    /// step before it survives.** Dropping the folded step the moment it moved nothing made the
    /// drag's next tick fold into the previous, unrelated step, so one ⌘Z took back both. A slider
    /// clamped at a bound (Intensity at 100%) passes through its start easily.
    func testADragThroughItsStartDoesNotSwallowThePreviousStep() {
        var store = EditDocumentStore()
        let previous = EditChange(before: document(), after: document(vibrance: 0.3))
        store.record(previous, for: a)

        store.record(EditChange(before: document(vibrance: 0.3), after: document(exposure: 0.8, vibrance: 0.3)),
                     for: a)
        store.record(EditChange(before: document(exposure: 0.8, vibrance: 0.3), after: document(vibrance: 0.3)),
                     for: a, extendingLast: true)
        store.record(EditChange(before: document(vibrance: 0.3), after: document(exposure: 0.5, vibrance: 0.3)),
                     for: a, extendingLast: true)
        store.finishStep(for: a)

        XCTAssertEqual(store.undo(document(exposure: 0.5, vibrance: 0.3), for: a), document(vibrance: 0.3),
                       "the drag is one step, and undoing it must leave the vibrance step alone")
        XCTAssertEqual(store.undo(document(vibrance: 0.3), for: a), document())
        XCTAssertFalse(store.canUndo(a))
    }

    func testANoOpChangeIsNotRecorded() {
        var store = EditDocumentStore()
        store.record(EditChange(before: document(exposure: 1), after: document(exposure: 1)), for: a)
        XCTAssertFalse(store.canUndo(a))
    }

    func testHistoryIsBounded() {
        var store = EditDocumentStore()
        for step in 0..<(EditDocumentStore.historyLimit + 10) {
            store.record(EditChange(before: document(exposure: Double(step)),
                                    after: document(exposure: Double(step + 1))), for: a)
        }
        var current = document(exposure: Double(EditDocumentStore.historyLimit + 10))
        var undone = 0
        while let previous = store.undo(current, for: a) {
            current = previous
            undone += 1
        }
        XCTAssertEqual(undone, EditDocumentStore.historyLimit)
    }

    /// An image never developed reads as neutral, the decoder's own as-shot rendering, and a
    /// neutral develop is not stored — absent already means it.
    func testDevelopIsPerImageAndNeutralByDefault() {
        var store = EditDocumentStore()
        var develop = RAWDevelopSettings.neutral
        develop.neutralTemperature = 3200
        store.setDevelop(develop, for: a)

        XCTAssertEqual(store.develop(for: a), develop)
        XCTAssertEqual(store.develop(for: b), .neutral)

        store.setDevelop(.neutral, for: a)
        XCTAssertEqual(store, EditDocumentStore(), "a neutral develop should leave nothing stored")
    }

    /// A file is one image however its path was spelled — the folder scan's enumerator may hand
    /// back `/private/var/…` where a panel or a drop said `/var/…`. A real file, because
    /// `resolvingSymlinksInPath` only normalizes that prefix for a path that exists; keys are only
    /// ever made for a file that was just opened.
    func testAFileIsOneImageHoweverItsPathIsSpelled() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("EditDocumentStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("x.dng")
        try Data("x".utf8).write(to: file)

        let path = file.resolvingSymlinksInPath().path
        let other = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : "/private" + path
        guard FileManager.default.fileExists(atPath: other) else {
            throw XCTSkip("the temporary directory has no /private twin here: \(path)")
        }
        XCTAssertEqual(ImageKey(fileURL: URL(fileURLWithPath: other)), ImageKey(fileURL: file))
        XCTAssertEqual(ImageKey(fileURL: directory.appendingPathComponent("../\(directory.lastPathComponent)/x.dng")),
                       ImageKey(fileURL: file))
        XCTAssertNotEqual(ImageKey(fileURL: directory.appendingPathComponent("y.dng")), ImageKey(fileURL: file))
    }
}
