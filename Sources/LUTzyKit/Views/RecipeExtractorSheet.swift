import SwiftUI
import UniformTypeIdentifiers

/// Modal sheet for deriving a .cube LUT from one or more (RAW, JPEG) pairs.
/// Scratch-mode: the derived LUT lives in `coordinator.derivedLUT` until the
/// user clicks Save. Observes `DeriveCoordinator` directly rather than the
/// whole app view model — this sheet touches nothing else.
struct RecipeExtractorSheet: View {
    let coordinator: DeriveCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var pairs = DerivePairs()
    @State private var name: String = ""

    /// Which files the importer is choosing. Kept apart from `isImporting` because SwiftUI clears
    /// that binding before it reports the result, and the result has to know where it goes.
    @State private var importTarget = ImportTarget.several
    @State private var isImporting = false

    private enum ImportTarget {
        case several
        case slot(DerivePairs.Kind, DerivePairs.Row.ID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 8)

            Form {
                // First, so it is on screen however many pairs there are.
                if let report = coordinator.report, !coordinator.isDeriving {
                    Section {
                        RecipeReportView(report: report)
                    } header: {
                        HStack {
                            Text("Result")
                            Spacer()
                            Button("Derive again") { coordinator.derive(pairs: pairs.complete) }
                                .buttonStyle(.link)
                                .disabled(pairs.complete.isEmpty)
                        }
                    }
                }

                Section {
                    ForEach(pairs.rows) { pairRow($0) }
                    Button("Add Files…") { choose(.several) }
                } header: {
                    Text("Pairs")
                } footer: {
                    Text(pairsHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .disabled(coordinator.isDeriving)

                Section {
                    LabeledContent("Name") {
                        TextField("", text: $name)
                    }
                    Picker("Cube size", selection: Bindable(coordinator).cubeSize) {
                        ForEach(RecipeExtractor.Options.cubeSizeChoices, id: \.self) { size in
                            Text("\(size)³").tag(size)
                        }
                    }
                    .disabled(coordinator.isDeriving)
                } footer: {
                    Text("33 suits most looks. 17 is smoother but coarser; 65 keeps finer color detail but fills more of the cube by interpolation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)

            footerButtons
                .padding(20)
        }
        .frame(width: 560)
        .frame(minHeight: coordinator.report == nil ? 340 : 540, maxHeight: 640)
        // Anywhere but on a slot, which takes the drop itself.
        .dropDestination(for: URL.self) { items, _ in
            guard !coordinator.isDeriving else { return false }
            return pairs.add(items)
        }
        .onChange(of: pairs.rows.first?.raw) { _, raw in
            guard name.isEmpty, let raw else { return }
            name = raw.deletingPathExtension().lastPathComponent + " Look"
        }
        // Picked and dropped URLs are security-scoped, and the sandboxed app target can read them
        // only between these two calls. Following the list keeps them matched however a file comes
        // or goes; a derive only ever runs on files that are in it.
        .onChange(of: pairs.urls) { old, new in
            for url in new.subtracting(old) { _ = url.startAccessingSecurityScopedResource() }
            for url in old.subtracting(new) { url.stopAccessingSecurityScopedResource() }
        }
        .onDisappear {
            for url in pairs.urls { url.stopAccessingSecurityScopedResource() }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: importTypes,
            allowsMultipleSelection: allowsSeveral
        ) { result in
            guard case .success(let urls) = result else { return }
            switch importTarget {
            case .several:
                pairs.add(urls)
            case .slot(let kind, let row):
                if let url = urls.first { pairs.set(url, as: kind, in: row) }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Derive LUT from RAW and JPEG")
                .font(.headline)
            Text("LUTzy compares each JPEG to a neutral render of its RAW and saves the difference as a .cube LUT. Both files of a pair must be the same frame.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Pairs

    private func pairRow(_ row: DerivePairs.Row) -> some View {
        HStack(spacing: 8) {
            fileSlot(.raw, holding: row.raw, in: row)
            fileSlot(.jpg, holding: row.jpg, in: row)
            Button {
                pairs.remove(row.id)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove this pair")
            .accessibilityLabel("Remove pair \((row.raw ?? row.jpg)?.lastPathComponent ?? "")")
            .disabled(row.raw == nil && row.jpg == nil)
        }
    }

    private func fileSlot(_ kind: DerivePairs.Kind, holding url: URL?, in row: DerivePairs.Row) -> some View {
        Button {
            choose(.slot(kind, row.id))
        } label: {
            Label(url?.lastPathComponent ?? (kind == .raw ? "Choose RAW…" : "Choose JPEG…"), systemImage: "doc")
                .foregroundStyle(url == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .help(url?.lastPathComponent ?? "Choose a file or drop one here")
        .dropDestination(for: URL.self) { items, _ in
            // One file of the right kind goes where it was dropped, whatever it is called. Anything
            // else is sorted by name, as a drop elsewhere on the sheet is.
            guard !coordinator.isDeriving else { return false }
            if items.count == 1, pairs.set(items[0], as: kind, in: row.id) { return true }
            return pairs.add(items)
        }
    }

    private var pairsHint: String {
        switch pairs.unmatchedCount {
        case 0:
            "One pair is enough. Three to five photos with different colors give a LUT that suits other photos better. Shoot them all with the same picture settings. Files with the same name are paired for you."
        case 1:
            "One file has no partner and will be left out. Choose the other file, or drop it on the empty slot."
        case let count:
            "\(count) files have no partner and will be left out. Choose the other files, or drop them on the empty slots."
        }
    }

    // MARK: - Choosing files

    private func choose(_ target: ImportTarget) {
        importTarget = target
        isImporting = true
    }

    private var allowsSeveral: Bool {
        if case .several = importTarget { true } else { false }
    }

    private var importTypes: [UTType] {
        switch importTarget {
        case .several: Self.rawTypes + [.jpeg]
        case .slot(.raw, _): Self.rawTypes
        case .slot(.jpg, _): [.jpeg]
        }
    }

    // MARK: - Footer buttons

    private var footerButtons: some View {
        HStack {
            if coordinator.isDeriving {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: coordinator.progress)
                    Text(coordinator.stage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.trailing, 12)
            } else {
                Spacer()
            }

            if coordinator.derivedLUT != nil {
                Button("Close") {
                    coordinator.dismiss()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button("Save to LUT Folder…") {
                    coordinator.saveDialog(suggestedName: name.isEmpty ? nil : name)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") {
                    coordinator.dismiss()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button(pairs.complete.count > 1 ? "Derive from \(pairs.complete.count) Pairs" : "Derive") {
                    coordinator.derive(pairs: pairs.complete)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(pairs.complete.isEmpty || coordinator.isDeriving)
            }
        }
    }

    // MARK: - File types

    /// `.rawImage` covers every RAW format the system knows; the extensions catch one it types as
    /// something else.
    private static let rawTypes: [UTType] =
        [.rawImage] + ImageDecoder.rawExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
}
