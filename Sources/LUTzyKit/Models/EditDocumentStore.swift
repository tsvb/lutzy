import Foundation

/// Which image an edit belongs to — Phase 2 Step 11.
///
/// **Not `ImageCollection.Item.id`**, which is what `docs/PHASE2_SPEC.md` §6 and §7 proposed. That id
/// is a `UUID` minted every time an item is built, so a ⌘R rescan would give every image a new one
/// and orphan its edits; and a one-off open has no item at all. A file is named by its path instead,
/// resolved so that `/var/…` and `/private/var/…` are one image. Only an image with no file — a
/// Photos import, dropped bytes — falls back to an id, which is stable for as long as its item is.
enum ImageKey: Hashable, Sendable {
    case file(String)
    case imported(UUID)

    /// Resolution normalizes `/private/var` against `/var` only for a path that exists, which is
    /// always the case here: a key is made for a file that was just opened, or just scanned.
    init(fileURL: URL) {
        self = .file(fileURL.standardizedFileURL.resolvingSymlinksInPath().path)
    }
}

/// One undoable change: the whole document before and after it.
///
/// Whole documents because they are small — `adjustments` is sparse and `lut` is an ID, so a
/// snapshot is a few dozen bytes. What makes it more than a snapshot is how it is applied.
struct EditChange: Equatable, Sendable {
    var before: EditDocument
    var after: EditDocument

    /// `current` with this change taken back, and nothing else.
    ///
    /// **Field by field, not "restore `before`".** The look is shared across images (§8.4, as
    /// decided at Step 11) while undo is per image, so between making this change and undoing it the
    /// user may have changed another part of the look on another image. Restoring the whole of
    /// `before` would silently revert that too. Instead, only what this change moved is moved back:
    /// each adjustment control, the LUT and its intensity separately, and the develop settings —
    /// which are per image, so this image's own history is the only thing that ever changes them.
    func reverting(_ current: EditDocument) -> EditDocument {
        Self.patch(current, from: after, to: before)
    }

    /// `current` with this change made again — the same patch, the other way.
    func reapplying(_ current: EditDocument) -> EditDocument {
        Self.patch(current, from: before, to: after)
    }

    /// Whether this change moves nothing — a drag that came back to where it started.
    var isEmpty: Bool { Self.patch(before, from: before, to: after) == before }

    private static func patch(
        _ current: EditDocument, from old: EditDocument, to new: EditDocument
    ) -> EditDocument {
        var result = current
        if old.rawDevelop != new.rawDevelop { result.rawDevelop = new.rawDevelop }
        if old.lut.lutID != new.lut.lutID { result.lut.lutID = new.lut.lutID }
        if old.lut.intensity != new.lut.intensity { result.lut.intensity = new.lut.intensity }
        // Per control rather than per array, for the reason above: undoing an exposure change must
        // not take back a vibrance change made since. Every node the app writes is reachable
        // through a control — `AdjustmentControl` covers all five cases — so nothing is missed.
        for control in AdjustmentControl.allCases {
            let target = control.value(in: new.adjustments)
            if control.value(in: old.adjustments) != target {
                result.adjustments = control.setting(target, in: result.adjustments)
            }
        }
        return result
    }
}

/// Per-image edit state for one window — Phase 2 Step 11.
///
/// Holds what belongs to each image rather than to the look: its RAW develop settings, and its
/// own undo and redo history. A pure value, so the whole contract is testable without a view model.
///
/// **Session only.** `EditDocument` is `Codable`, so persisting this is possible (§8.8), but it was
/// decided at Step 11 to keep it in memory for now.
struct EditDocumentStore: Equatable {

    /// How many steps each image remembers. Snapshots are small, so this is about bounding growth
    /// over a long session rather than about memory pressure.
    static let historyLimit = 200

    private var developByImage: [ImageKey: RAWDevelopSettings] = [:]
    private var undoStacks: [ImageKey: [EditChange]] = [:]
    private var redoStacks: [ImageKey: [EditChange]] = [:]
    /// Redo history set aside by a step that is still open, until the step is closed: restored if
    /// the step turns out to move nothing (`finishStep`), dropped otherwise. See `record`.
    private var setAsideRedo: [ImageKey: [EditChange]] = [:]

    /// An image's develop settings: what was left on it, or `.neutral` — the decoder's own as-shot
    /// rendering — for an image not yet developed.
    func develop(for key: ImageKey) -> RAWDevelopSettings {
        developByImage[key] ?? .neutral
    }

    /// Remember `develop` for `key`. A neutral one is not stored, since absent already means it.
    mutating func setDevelop(_ develop: RAWDevelopSettings, for key: ImageKey) {
        developByImage[key] = develop.isNeutral ? nil : develop
    }

    func canUndo(_ key: ImageKey) -> Bool { !(undoStacks[key] ?? []).isEmpty }
    func canRedo(_ key: ImageKey) -> Bool { !(redoStacks[key] ?? []).isEmpty }

    /// Record a change made to `key`. A new change clears that image's redo history, as everywhere
    /// — but only a change that moves something, and only for good once its step is closed.
    ///
    /// **A step that ends up moving nothing gives Redo back.** A drag that wanders and comes back to
    /// where it started is dropped by `finishStep`, and before this it had already cleared Redo on
    /// its first tick: the user lost their redo history to an edit that, in the end, never happened.
    /// So the redo history a new step clears is set aside rather than discarded, and `finishStep`
    /// restores it if the step is dropped. A change that moves nothing and opens no step (a reset
    /// of a control already at its default) never touches Redo at all.
    ///
    /// `extendingLast` folds it into the most recent step instead — a slider drag is many changes
    /// and one step. The folded step keeps its original `before`.
    ///
    /// **A folded step is kept even while it moves nothing.** A drag can pass back through where
    /// it started — a slider clamped at a bound does exactly that — and dropping the step there
    /// would make the drag's next tick fold into the step *before* it, so one ⌘Z would take back
    /// both. A drag that ends where it started is cleared by `finishStep(for:)` instead, once the
    /// drag is over.
    mutating func record(_ change: EditChange, for key: ImageKey, extendingLast: Bool = false) {
        var stack = undoStacks[key] ?? []
        if extendingLast, var last = stack.popLast() {
            last.after = change.after
            stack.append(last)
            // Normally already empty — the step being extended cleared it when it opened. Not when
            // a drag's first change moved nothing and opened no step, so this tick folds into the
            // step before it: that is still a change, and it must not leave a stale Redo behind.
            redoStacks[key] = nil
        } else if !change.isEmpty {
            stack.append(change)
            // A new step: set Redo aside until it is known whether this step survives.
            setAsideRedo[key] = redoStacks[key]
            redoStacks[key] = nil
        } else {
            return
        }
        if stack.count > Self.historyLimit { stack.removeFirst(stack.count - Self.historyLimit) }
        undoStacks[key] = stack.isEmpty ? nil : stack
    }

    /// Close `key`'s most recent step: a drag has ended, or the image is being left. One that
    /// came back to where it started is dropped, so it never costs a ⌘Z that changes nothing.
    mutating func finishStep(for key: ImageKey) {
        let setAside = setAsideRedo.removeValue(forKey: key)
        guard let last = undoStacks[key]?.last, last.isEmpty else { return }
        undoStacks[key]?.removeLast()
        if undoStacks[key]?.isEmpty == true { undoStacks[key] = nil }
        // The step never happened, so neither did clearing Redo.
        if let setAside { redoStacks[key] = setAside }
    }

    /// Take back `key`'s most recent step from `current`; `nil` when there is nothing to undo.
    mutating func undo(_ current: EditDocument, for key: ImageKey) -> EditDocument? {
        finishStep(for: key)
        guard let change = undoStacks[key]?.popLast() else { return nil }
        if undoStacks[key]?.isEmpty == true { undoStacks[key] = nil }
        redoStacks[key, default: []].append(change)
        return change.reverting(current)
    }

    /// Make `key`'s most recently undone step again; `nil` when there is nothing to redo.
    mutating func redo(_ current: EditDocument, for key: ImageKey) -> EditDocument? {
        guard let change = redoStacks[key]?.popLast() else { return nil }
        if redoStacks[key]?.isEmpty == true { redoStacks[key] = nil }
        undoStacks[key, default: []].append(change)
        return change.reapplying(current)
    }
}
