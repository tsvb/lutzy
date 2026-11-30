import SwiftUI

/// The Settings window (⌘,). Reached from the executable through `ContentView.settings`, so the
/// kit keeps its two public types.
struct SettingsView: View {
    @AppStorage(AppPreference.defaultSideBySide) private var defaultSideBySide = true
    @AppStorage(AppPreference.showSourceBrowserOnRestore) private var showSourceBrowserOnRestore = true
    @AppStorage(AppPreference.defaultExportFormat) private var defaultExportFormat = ExportFormat.jpeg.rawValue
    @AppStorage(AppPreference.collapsedLUTCategories) private var collapsedLUTCategories = ""
    @AppStorage(AppPreference.automaticUpdateChecks) private var automaticUpdateChecks = true
    @AppStorage(AppPreference.exportJPEGQuality) private var exportJPEGQuality = ExportOptions.defaultJPEGQuality
    /// 0 is full resolution — see `ExportOptions.maxLongEdge`.
    @AppStorage(AppPreference.exportMaxLongEdge) private var exportMaxLongEdge = 0
    @AppStorage(AppPreference.exportIncludesMetadata) private var exportIncludesMetadata = true
    @AppStorage(AppPreference.exportRemovesLocation) private var exportRemovesLocation = false

    var body: some View {
        Form {
            Section {
                Toggle("Start in side-by-side view", isOn: $defaultSideBySide)
                Toggle("Show the source browser when a folder is restored", isOn: $showSourceBrowserOnRestore)
                Picker("Export format", selection: $defaultExportFormat) {
                    ForEach(ExportFormat.allCases) { format in
                        Text(format.rawValue).tag(format.rawValue)
                    }
                }
            } header: {
                Text("At launch")
            } footer: {
                Text("Applied the next time LUTzy opens. The toolbar changes the current window.")
            }

            Section {
                LabeledContent("JPEG quality") {
                    HStack(spacing: 8) {
                        Slider(value: $exportJPEGQuality, in: ExportOptions.jpegQualityRange, step: 0.01)
                            .frame(width: 160)
                            .accessibilityLabel("JPEG quality")
                        Text("\(Int((exportJPEGQuality * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                Picker("Size", selection: $exportMaxLongEdge) {
                    Text("Full resolution").tag(0)
                    ForEach(ExportOptions.longEdgeChoices, id: \.self) { edge in
                        Text("\(edge) px long edge").tag(edge)
                    }
                }
                Toggle("Include photo metadata", isOn: $exportIncludesMetadata)
                Toggle("Remove GPS location", isOn: $exportRemovesLocation)
                    .disabled(!exportIncludesMetadata)
            } header: {
                Text("Export")
            } footer: {
                Text("Applies to Export and Export All from the next export on. Quality affects JPEG only; a smaller source is never enlarged. Metadata is the source's capture date, camera, lens, exposure and location.")
            }

            Section("LUT library") {
                LabeledContent("Folder") {
                    HStack(spacing: 8) {
                        if let name = LUTLibrary.currentFolderName {
                            Text(name)
                                .foregroundStyle(.secondary)
                        }
                        Button("Choose…") {
                            NotificationCenter.default.post(name: .chooseLUTFolder, object: nil)
                        }
                    }
                }
                LabeledContent("Collapsed folders") {
                    Button("Expand All") { collapsedLUTCategories = "" }
                        .disabled(collapsedLUTCategories.isEmpty)
                }
            }

            Section {
                Toggle("Check for updates automatically", isOn: $automaticUpdateChecks)
                LabeledContent("Version") {
                    HStack(spacing: 8) {
                        Text(AppVersion.current?.description ?? "development build")
                            .foregroundStyle(.secondary)
                        Button("Check Now") {
                            NotificationCenter.default.post(name: .checkForUpdates, object: nil)
                        }
                    }
                }
            } header: {
                Text("Updates")
            } footer: {
                Text("Once a day, LUTzy looks at its GitHub releases. An update is installed only after its signature is verified against this copy.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }
}

public extension ContentView {
    /// The body of the app's `Settings` scene.
    static var settings: some View { SettingsView() }
}
