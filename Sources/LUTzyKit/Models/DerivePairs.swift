import Foundation

/// The Derive sheet's list of pairs while the user fills it in.
///
/// A value type apart from the view so the matching can be tested. Matching goes by file name, the
/// one thing a camera's RAW and JPG of a frame reliably share. **Files whose names differ are never
/// paired by guesswork**: two unrelated frames from one camera have the same shape, so the
/// extractor's geometry check would pass them and fit a LUT to nonsense. They get a row each, and the
/// user puts them together.
struct DerivePairs {

    /// One pair, complete or still waiting for a file.
    struct Row: Identifiable {
        let id = UUID()
        fileprivate(set) var raw: URL?
        fileprivate(set) var jpg: URL?

        fileprivate var isEmpty: Bool { raw == nil && jpg == nil }
    }

    enum Kind {
        case raw, jpg

        init?(_ url: URL) {
            let ext = url.pathExtension.lowercased()
            if ImageDecoder.rawExtensions.contains(ext) {
                self = .raw
            } else if ["jpg", "jpeg"].contains(ext) {
                self = .jpg
            } else {
                return nil
            }
        }

        fileprivate var slot: WritableKeyPath<Row, URL?> { self == .raw ? \.raw : \.jpg }
        fileprivate var other: Kind { self == .raw ? .jpg : .raw }
    }

    /// Never empty: with nothing chosen there is one blank row to fill.
    private(set) var rows: [Row] = [Row()]

    /// The rows with both files, in order: what a derive runs on.
    var complete: [RecipeExtractor.Pair] {
        rows.compactMap { row in
            guard let raw = row.raw, let jpg = row.jpg else { return nil }
            return RecipeExtractor.Pair(rawURL: raw, jpgURL: jpg)
        }
    }

    /// Rows with one file and not the other, which a derive leaves out.
    var unmatchedCount: Int {
        rows.count { ($0.raw == nil) != ($0.jpg == nil) }
    }

    var urls: Set<URL> {
        Set(rows.flatMap { [$0.raw, $0.jpg].compactMap(\.self) })
    }

    /// Add any number of files, each to the row holding its partner, or else to a row of its own.
    /// Files already listed, and anything that is neither a RAW nor a JPG, are skipped. Returns
    /// whether anything was added.
    @discardableResult
    mutating func add(_ files: [URL]) -> Bool {
        var added = false
        for file in files {
            guard let kind = Kind(file), !urls.contains(file) else { continue }
            let index = partnerIndex(for: file, kind: kind) ?? rows.firstIndex(where: \.isEmpty)
            if let index {
                rows[index][keyPath: kind.slot] = file
            } else {
                var row = Row()
                row[keyPath: kind.slot] = file
                rows.append(row)
            }
            added = true
        }
        return added
    }

    /// Put `file` in one particular row, replacing what was there and taking it out of any other
    /// row — how the user pairs files whose names differ. Returns false for a file of the wrong kind.
    @discardableResult
    mutating func set(_ file: URL, as kind: Kind, in id: Row.ID) -> Bool {
        guard Kind(file) == kind, rows.contains(where: { $0.id == id }) else { return false }
        for index in rows.indices {
            if rows[index].id == id {
                rows[index][keyPath: kind.slot] = file
            } else if rows[index][keyPath: kind.slot] == file {
                rows[index][keyPath: kind.slot] = nil
            }
        }
        rows.removeAll { $0.isEmpty }
        return true
    }

    mutating func remove(_ id: Row.ID) {
        rows.removeAll { $0.id == id }
        if rows.isEmpty { rows = [Row()] }
    }

    /// The row waiting for this file: same name, its own slot free. One from the same folder wins,
    /// because cameras reuse numbers and a card's folders can hold two frames called L1000001.
    private func partnerIndex(for file: URL, kind: Kind) -> Int? {
        let name = Self.name(of: file)
        let waiting = rows.indices.filter {
            guard rows[$0][keyPath: kind.slot] == nil,
                  let partner = rows[$0][keyPath: kind.other.slot] else { return false }
            return Self.name(of: partner) == name
        }
        let folder = file.deletingLastPathComponent()
        return waiting.first {
            rows[$0][keyPath: kind.other.slot]?.deletingLastPathComponent() == folder
        } ?? waiting.first
    }

    private static func name(of url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.lowercased()
    }
}
