import Foundation

/// The `UserDefaults` keys behind the Settings window (⌘,).
///
/// Three of these are *launch* defaults: `AppViewModel` and `ExportCoordinator` read them once in
/// `init`, because an `@Observable` class cannot host `@AppStorage` (the macro rejects other
/// property wrappers, and `@AppStorage` needs a view to invalidate anyway). The Settings copy says
/// so. `collapsedLUTCategories` is the exception — the sidebar reads it live through `@AppStorage`,
/// so "Expand All" in Settings takes effect on screen at once.
///
/// Not `PreferenceKey`, which is a SwiftUI protocol every view file would shadow.
enum AppPreference {
    /// Folder names collapsed in the LUT sidebar, newline-separated. (Was a `[String]`; a value in
    /// the old shape reads as the default, i.e. everything expanded, and is rewritten on first use.)
    static let collapsedLUTCategories = "lutzy.collapsedLUTCategories"
    /// Whether a new window starts in side-by-side comparison. Default `true`.
    static let defaultSideBySide = "lutzy.defaultSideBySide"
    /// Whether restoring the source folder at launch also shows the browser. Default `true`.
    static let showSourceBrowserOnRestore = "lutzy.showSourceBrowserOnRestore"
    /// `ExportFormat.rawValue` to start with. Default JPEG.
    static let defaultExportFormat = "lutzy.defaultExportFormat"
    /// `ExportOptions.jpegQuality`, a `Double` in 0.5…1.
    static let exportJPEGQuality = "lutzy.exportJPEGQuality"
    /// `ExportOptions.maxLongEdge` in pixels; 0 or absent means full resolution.
    static let exportMaxLongEdge = "lutzy.exportMaxLongEdge"
    /// Whether exports carry the source's EXIF/TIFF/GPS/IPTC metadata. Default `true`.
    static let exportIncludesMetadata = "lutzy.exportIncludesMetadata"
    /// Whether exports drop GPS location even when metadata is carried. Default `false`.
    static let exportRemovesLocation = "lutzy.exportRemovesLocation"
    /// Whether the launch-time release check runs. Default `true`. Read live by `UpdateCoordinator`.
    static let automaticUpdateChecks = "lutzy.automaticUpdateChecks"
    /// `Date` of the last completed release check, automatic or manual.
    static let lastUpdateCheck = "lutzy.lastUpdateCheck"
    /// A version string the user chose to skip; the automatic check stays quiet about it.
    static let skippedUpdateVersion = "lutzy.skippedUpdateVersion"
}

extension UserDefaults {
    /// `bool(forKey:)` returns `false` for an absent key, which is the wrong default for most
    /// preferences; this one distinguishes "unset" from "off".
    func bool(forKey key: String, default fallback: Bool) -> Bool {
        object(forKey: key) as? Bool ?? fallback
    }
}
