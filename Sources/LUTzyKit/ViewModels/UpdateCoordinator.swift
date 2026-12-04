import Foundation
import AppKit
import Observation
import os

/// Owns the update flow: the daily background check, the manual one, the sheet, and the install.
///
/// Two checks with different manners. The **automatic** check runs at launch when a day has passed,
/// says nothing unless there is something newer than both the running version and a version the
/// user has chosen to skip, and swallows failures — a laptop without Wi-Fi does not need an alert
/// about GitHub. The **manual** check (LUTzy ▸ Check for Updates…) reports whatever it finds: newer,
/// up to date, skipped-but-newer, or the error.
///
/// The feed is injected as a closure so a test can drive every phase without a network; the
/// installer is injected the same way so a test never swaps a bundle. `AppVersion.current` is
/// injected too, because a test process has no `CFBundleShortVersionString`.
@Observable
@MainActor
final class UpdateCoordinator {

    enum Phase: Equatable {
        case checking
        case upToDate
        case available(Release)
        case downloading(Release)
        case installing(Release)
        /// The sandboxed path's end: the disk image is in Downloads, at this URL, and open.
        case downloaded(Release, URL)
        case failed(String)
    }

    typealias Fetch = @Sendable () async throws -> Release
    typealias Install = @Sendable (Release) async throws -> URL
    /// The sandboxed path's download: verify the disk image and put it in Downloads.
    typealias Download = @Sendable (Release) async throws -> URL

    private(set) var phase: Phase?
    var isSheetPresented = false

    /// What the sheet's install button does: replace and relaunch, download and reveal (a
    /// sandboxed build), or open the release page (an unsigned one).
    let method: UpdateInstaller.Method
    let currentVersion: AppVersion?

    @ObservationIgnored private let fetch: Fetch
    @ObservationIgnored private let install: Install
    @ObservationIgnored private let downloadToDownloads: Download
    @ObservationIgnored private let reveal: @MainActor (URL) -> Void
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var task: Task<Void, Never>?

    static let automaticInterval: TimeInterval = 24 * 60 * 60

    /// `log stream --predicate 'subsystem == "com.timvbs.LUTzy"'` shows every step of a check and
    /// an install. This is the only way to see what the updater did on someone else's machine.
    nonisolated static let log = Logger(subsystem: "com.timvbs.LUTzy", category: "updates")

    init(
        currentVersion: AppVersion? = AppVersion.current,
        method: UpdateInstaller.Method = UpdateInstaller.currentMethod,
        defaults: UserDefaults = .standard,
        fetch: @escaping Fetch = { try await ReleaseFeed.fetchLatest() },
        install: @escaping Install = { try await UpdateInstaller.install($0) },
        downloadToDownloads: @escaping Download = { try await UpdateInstaller.downloadToDownloads($0) },
        reveal: @escaping @MainActor (URL) -> Void = UpdateCoordinator.openInFinder
    ) {
        self.currentVersion = currentVersion
        self.method = method
        self.defaults = defaults
        self.fetch = fetch
        self.install = install
        self.downloadToDownloads = downloadToDownloads
        self.reveal = reveal
    }

    /// Open the downloaded disk image — Finder mounts it and shows the app beside Applications — and
    /// select the file in Downloads, so it is easy to find again.
    static func openInFinder(_ dmg: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([dmg])
        NSWorkspace.shared.open(dmg)
    }

    // MARK: - Preferences

    var checksAutomatically: Bool {
        get { defaults.bool(forKey: AppPreference.automaticUpdateChecks, default: true) }
        set { defaults.set(newValue, forKey: AppPreference.automaticUpdateChecks) }
    }

    var lastCheck: Date? {
        get { defaults.object(forKey: AppPreference.lastUpdateCheck) as? Date }
        set { defaults.set(newValue, forKey: AppPreference.lastUpdateCheck) }
    }

    var skippedVersion: AppVersion? {
        get { defaults.string(forKey: AppPreference.skippedUpdateVersion).flatMap(AppVersion.init) }
        set { defaults.set(newValue?.description, forKey: AppPreference.skippedUpdateVersion) }
    }

    // MARK: - Checking

    /// True when the automatic check should run now: the preference is on, this is a packaged build
    /// with a version to compare, and the last check is older than a day (or never happened).
    var isAutomaticCheckDue: Bool {
        guard checksAutomatically, currentVersion != nil else { return false }
        guard let last = lastCheck else { return true }
        return Date().timeIntervalSince(last) >= Self.automaticInterval
    }

    /// The launch-time check. A no-op unless due; never shows anything but an available update.
    func checkAutomaticallyIfDue() {
        guard isAutomaticCheckDue else { return }
        check(userInitiated: false)
    }

    /// LUTzy ▸ Check for Updates…. Always reports.
    func checkNow() {
        check(userInitiated: true)
    }

    private func check(userInitiated: Bool) {
        if case .downloading = phase { return }
        if case .installing = phase { return }
        task?.cancel()
        if userInitiated {
            phase = .checking
            isSheetPresented = true
        }
        let fetch = self.fetch
        Self.log.info("check started (manual: \(userInitiated), running: \(self.currentVersion?.description ?? "dev"))")
        task = Task {
            let result: Result<Release, Error>
            do { result = .success(try await fetch()) } catch { result = .failure(error) }
            guard !Task.isCancelled else { return }
            lastCheck = Date()
            switch result {
            case .failure(let error):
                Self.log.error("check failed: \(error.localizedDescription)")
                if userInitiated { phase = .failed(error.localizedDescription) }
                else { phase = nil }
            case .success(let release):
                if isNewer(release) {
                    if userInitiated || release.version != skippedVersion {
                        Self.log.info("update available: \(release.version.description)")
                        phase = .available(release)
                        isSheetPresented = true
                    } else {
                        Self.log.info("update \(release.version.description) available but skipped")
                        phase = nil
                    }
                } else {
                    Self.log.info("up to date (latest \(release.version.description))")
                    phase = userInitiated ? .upToDate : nil
                }
            }
        }
    }

    /// Newer than the running version. A build with no version — `swift run` — treats every release
    /// as newer so a manual check still shows what is out there.
    func isNewer(_ release: Release) -> Bool {
        guard let current = currentVersion else { return true }
        return release.version > current
    }

    // MARK: - Acting on it

    func skip(_ release: Release) {
        skippedVersion = release.version
        dismiss()
    }

    func remindLater() {
        dismiss()
    }

    func openReleasePage(_ release: Release) {
        NSWorkspace.shared.open(release.pageURL)
        dismiss()
    }

    /// The sheet's install button, whatever this build can do with it.
    func install(_ release: Release) {
        switch method {
        case .replaceAndRelaunch: installAndRelaunch(release)
        case .downloadAndReveal: downloadAndReveal(release)
        case .releasePage: openReleasePage(release)
        }
    }

    /// A sandboxed build's install: download and verify the disk image, put it in Downloads, and
    /// open it for the user to drag across. Nothing in /Applications is touched — the sandbox could
    /// not, which is why this path exists.
    func downloadAndReveal(_ release: Release) {
        guard method == .downloadAndReveal else { return }
        Self.log.info("download started: \(release.version.description)")
        phase = .downloading(release)
        let download = self.downloadToDownloads
        task = Task {
            do {
                let placed = try await download(release)
                guard !Task.isCancelled else { return }
                phase = .downloaded(release, placed)
                reveal(placed)
            } catch {
                guard !Task.isCancelled else { return }
                Self.log.error("download failed: \(error.localizedDescription)")
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Download, verify, swap, relaunch. The sheet stays up and shows each stage; on failure the
    /// message replaces it and nothing has changed on disk.
    func installAndRelaunch(_ release: Release) {
        guard method == .replaceAndRelaunch else { return openReleasePage(release) }
        Self.log.info("install started: \(release.version.description)")
        phase = .downloading(release)
        let install = self.install
        task = Task {
            do {
                let installed = try await install(release)
                guard !Task.isCancelled else { return }
                Self.log.info("install landed at \(installed.path); relaunching")
                phase = .installing(release)
                // Let the sheet come down before asking the app to quit: see `relaunch`.
                isSheetPresented = false
                try? await Task.sleep(for: .milliseconds(300))
                UpdateInstaller.relaunch(installed)
            } catch {
                guard !Task.isCancelled else { return }
                Self.log.error("install failed: \(error.localizedDescription)")
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func dismiss() {
        isSheetPresented = false
        phase = nil
    }
}
