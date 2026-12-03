import Foundation
import AppKit
import Observation

/// Manages a collection of imported images with async thumbnail generation.
@Observable
@MainActor
final class ImageCollection {

    struct Item: Identifiable {
        let id = UUID()
        let url: URL?               // nil for Photos-imported items
        let displayName: String
        var thumbnail: NSImage?
        let imageData: Data?         // for PhotosPicker items without a URL
        /// Relative directory from the source-folder root ("" for top level).
        /// Drives the grouped file browser; empty for Photos imports.
        var subfolder: String = ""
        /// Which image's edits this is: what `openImage(url:)` keys the file by, worked out once
        /// here. Resolving a path is a file-system call per item, and Export All needs every
        /// item's key — so a folder scan, which builds its items off the main actor, resolves them
        /// there rather than leaving it to the export's main-actor snapshot (B26). Made by
        /// `ImageKey.init(fileURL:)` on the same URL, never derived more cheaply: a file that is
        /// itself a symlink would then get a different key and lose its develop on export.
        let key: ImageKey

        init(url: URL?, displayName: String, thumbnail: NSImage? = nil, imageData: Data?, subfolder: String = "") {
            self.url = url
            self.displayName = displayName
            self.thumbnail = thumbnail
            self.imageData = imageData
            self.subfolder = subfolder
            self.key = url.map(ImageKey.init(fileURL:)) ?? .imported(id)
        }
    }

    var items: [Item] = []
    var selectedIndex: Int = 0
    var isActive: Bool = false
    /// The persistent source folder, if one is set (nil for Photos imports or
    /// one-off single-image opens).
    var sourceFolderURL: URL?

    private static let bookmarkKey = "imageSourceFolderBookmark"
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    /// The in-flight folder scan. Its value is whether it published: `false` when something else
    /// took over the collection first (see `scanCompletion()`).
    @ObservationIgnored private var scanTask: Task<Bool, Never>?
    /// Folder whose security scope we hold open, released when we move on.
    ///
    /// `@ObservationIgnored` so it stays a plain stored property: `deinit` below is `nonisolated`
    /// under Swift 6, and the macro would otherwise turn this into a `@MainActor` accessor it may
    /// not call. Nothing on screen depends on it, so nothing is lost by not tracking it.
    @ObservationIgnored private var scopedURL: URL?

    deinit {
        scopedURL?.stopAccessingSecurityScopedResource()
    }

    var selectedItem: Item? {
        guard isActive, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    // MARK: - Source folder

    /// Set (and persist) a folder as the image source: saves a security-scoped
    /// bookmark, records the URL, and scans it. Mirrors `LUTLibrary`'s folder
    /// persistence so the source survives relaunches and the App Sandbox.
    func setSourceFolder(_ url: URL) {
        saveBookmark(for: url)
        sourceFolderURL = url
        loadFromFolder(url)
    }

    /// Restore a previously-chosen source folder on launch. Returns true if a
    /// folder was resolved; the scan itself runs asynchronously.
    @discardableResult
    func restoreSourceFolder() -> Bool {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return false }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ), url.startAccessingSecurityScopedResource() else { return false }

        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = url

        // A stale bookmark resolves this once but won't next launch; mint a
        // fresh one now that access is held.
        if isStale { saveBookmark(for: url) }

        sourceFolderURL = url
        loadFromFolder(url)
        return true
    }

    private func saveBookmark(for url: URL) {
        do {
            let bookmark = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        } catch {
            print("Failed to save source bookmark: \(error)")
        }
    }

    /// Re-scan the current source folder (e.g. after files change on disk), keeping `keeping`
    /// selected if the rescan still finds it.
    func refresh(keeping: URL? = nil) {
        guard let url = sourceFolderURL else { return }
        loadFromFolder(url, keeping: keeping)
    }

    /// Whether two file URLs name the same file, however each was spelled. A scan's URLs come from
    /// the enumerator, which may resolve `/var` to `/private/var` where another path did not.
    nonisolated static func isSameFile(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.standardizedFileURL.resolvingSymlinksInPath()
            == b.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Wait for the in-flight folder scan to finish, so callers that need to
    /// act on `items` (open the first image, say) can do so without racing it.
    ///
    /// Returns whether that scan published its items. `false` means it was superseded — a Photos
    /// import, a one-off open, a drop or another folder replaced the collection while it ran — and
    /// `items` now belong to whatever replaced it, so the caller should not act on them.
    @discardableResult
    func scanCompletion() async -> Bool {
        await scanTask?.value ?? false
    }

    /// Scan a folder recursively for supported images, recording each file's
    /// relative subfolder so the browser can group them. Items are ordered by
    /// subfolder, then natural filename order.
    ///
    /// The enumeration runs off the main actor — a deep folder on a slow or
    /// network volume would otherwise stall the window, and this runs during
    /// app launch when a source folder is restored.
    ///
    /// `keeping` is a file to leave selected once the scan lands — the image on screen, for a
    /// rescan. Without it, or if the scan no longer finds it, the first item is selected.
    func loadFromFolder(_ url: URL, keeping: URL? = nil) {
        thumbnailTask?.cancel()
        scanTask?.cancel()
        items = []
        selectedIndex = 0
        isActive = false

        scanTask = Task {
            // The row to select is found off the main actor too: matching `keeping` resolves a path,
            // and doing it per item on the main actor was the stall the scan moved off it to avoid.
            let (scanned, selected) = await Task.detached {
                let items = Self.scanFolder(url)
                let kept = keeping.map(ImageKey.init(fileURL:))
                return (items, items.firstIndex { $0.key == kept } ?? 0)
            }.value
            guard !Task.isCancelled else { return false }
            self.items = scanned
            self.selectedIndex = selected
            self.isActive = !scanned.isEmpty
            self.generateThumbnails()
            return true
        }
    }

    /// The blocking half of `loadFromFolder`. `nonisolated` so it can run on a
    /// background executor — it touches no instance state. Each item's `key` is resolved here.
    private nonisolated static func scanFolder(_ url: URL) -> [Item] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        // Resolve symlinks on both sides so the prefix math holds even when the
        // root is itself a symlink (e.g. /tmp → /private/tmp).
        let rootPath = url.resolvingSymlinksInPath().path
        var newItems: [Item] = []
        while let fileURL = enumerator.nextObject() as? URL {
            if Task.isCancelled { return [] }
            let ext = fileURL.pathExtension.lowercased()
            guard ImageDecoder.supportedExtensions.contains(ext) else { continue }
            let name = fileURL.deletingPathExtension().lastPathComponent
            let dir = fileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
            let subfolder = dir.hasPrefix(rootPath)
                ? String(dir.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : ""
            newItems.append(Item(url: fileURL, displayName: name, imageData: nil, subfolder: subfolder))
        }

        newItems.sort { a, b in
            if a.subfolder != b.subfolder {
                return a.subfolder.localizedStandardCompare(b.subfolder) == .orderedAscending
            }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
        return newItems
    }

    // MARK: - Data import (from Photos picker)

    /// Adopt a set of Photos-picker payloads as the collection.
    ///
    /// **The second thumbnail site.** `generateThumbnails` below is the obvious one; this one builds
    /// its thumbnails inline and is easy to miss when the thumbnail path moves — which is why
    /// `docs/PHASE2_SPEC.md` §6 names both explicitly. Step 7 pointed both at `Thumbnails`.
    func addFromData(_ dataItems: [(name: String, data: Data)]) {
        thumbnailTask?.cancel()
        // A folder scan still running (the launch restore, say) would otherwise land after this
        // and replace the import with the folder. `adopt` and `loadFromFolder` already cancel it.
        scanTask?.cancel()
        // A Photos import has no source folder, as `sourceFolderURL`'s own doc says — `clear()`
        // and `adopt` already cleared it. Left set, ⌘R rescanned the old folder over the import
        // and opened its first image. The persisted bookmark is untouched, as in `clear()`.
        sourceFolderURL = nil
        items = []
        selectedIndex = 0

        var newItems: [Item] = []
        for item in dataItems {
            let thumb = Thumbnails.generate(from: item.data)
            newItems.append(Item(url: nil, displayName: item.name, thumbnail: thumb, imageData: item.data))
        }
        self.items = newItems
        self.isActive = !items.isEmpty
    }

    // MARK: - URL import (dropped files)

    /// Adopt a set of files — several images dropped at once — as the collection, in the order
    /// given. There is no source folder: like a Photos import, this is a one-off set, so the
    /// persisted folder bookmark is untouched and `sourceFolderURL` is cleared.
    ///
    /// Unlike a folder scan, this resolves each item's `key` on the main actor. It is the same
    /// number of calls Export All used to make there, moved to the drop, and for files the user has
    /// just dragged in — not a folder restored at launch from a volume that may be slow to answer.
    func adopt(urls: [URL]) {
        thumbnailTask?.cancel()
        scanTask?.cancel()
        sourceFolderURL = nil
        selectedIndex = 0
        items = urls.map { url in
            Item(url: url, displayName: url.deletingPathExtension().lastPathComponent, imageData: nil)
        }
        isActive = !items.isEmpty
        generateThumbnails()
    }

    // MARK: - Navigation

    func selectNext() {
        guard isActive, selectedIndex < items.count - 1 else { return }
        selectedIndex += 1
    }

    func selectPrevious() {
        guard isActive, selectedIndex > 0 else { return }
        selectedIndex -= 1
    }

    /// Clear the in-session collection (e.g. when opening a one-off single
    /// image). The persisted source-folder bookmark is left intact so it still
    /// restores on next launch; only the live browsing state is dropped.
    func clear() {
        thumbnailTask?.cancel()
        // As in `addFromData`: a scan still running would repopulate the collection under a
        // one-off open.
        scanTask?.cancel()
        items = []
        selectedIndex = 0
        isActive = false
        sourceFolderURL = nil
    }

    /// Close the folder for good: what `clear()` does, and also forget the persisted source folder
    /// and let go of its security scope. For Close Image — the user has said they are done with the
    /// folder, so neither the next launch nor a new window should reopen it.
    ///
    /// The bookmark is one app-wide preference, so this forgets it for every window. That is the
    /// same reach `setSourceFolder` has when it records one.
    func close() {
        clear()
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    // MARK: - Thumbnail generation

    /// Fill in each file-backed item's thumbnail, off the main actor.
    ///
    /// The detached task used to capture `ImageProcessor.shared` — a non-`Sendable` class crossing
    /// an isolation boundary, the hazard `docs/PHASE2_SPEC.md` §2 flags. `Thumbnails` is stateless,
    /// so only the `URL` crosses now.
    private func generateThumbnails() {
        thumbnailTask = Task {
            for i in items.indices {
                guard !Task.isCancelled else { return }
                guard items[i].thumbnail == nil, let url = items[i].url else { continue }

                // Remember which item this thumbnail belongs to: `items` can be
                // replaced by a refresh while the decode is in flight, and an
                // index alone would then point at a different file.
                let itemID = items[i].id

                let thumb = await Task.detached {
                    Thumbnails.generate(from: url)
                }.value

                guard !Task.isCancelled else { return }
                guard let current = items.firstIndex(where: { $0.id == itemID }) else { continue }
                items[current].thumbnail = thumb
            }
        }
    }
}
