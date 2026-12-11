import SwiftUI
import PDFKit
import StreamCore
import UniformTypeIdentifiers

/// G06 (issue #113): Sources › PDF and Slides in Settings — the PDF/slide-deck
/// source registry + page-navigation UI, as grouped-form sections. Every
/// registered `.pdf` source gets a section titled with its name: the
/// document and its page count, the navigation the issue requires
/// (previous/next page, a jump slider with "X of N", thumbnail taps), the
/// fit/fill framing picker, then Rename and Remove. A last section adds a
/// document.
///
/// Every navigation action routes through the W05 dispatcher (program-aware
/// session state, never undoable — the A02 media-transport precedent): page
/// state lives in the dispatcher's `PDFDeckStore` per SOURCE, so the preview
/// and program engines paint the same page on their next tick and navigation
/// can never fork between canvases. Page controls stay out of the output:
/// only the engine's rasterized page pixels composite.
///
/// Documents import through the P03 asset library as PROJECT COPIES (the
/// packaging criterion — the project owns the bytes) and register usage
/// under the `pdfSource/<sourceID>` site key; relink replaces the asset's
/// content in place, keeping the source identity.
///
/// The view reads `SceneStore` and `StudioCommandDispatcher` from the
/// environment — the dispatcher owns `pdfDecks` and `assetLibrary`, so no
/// extra injection.
struct PDFSourceSectionView: View {
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    @State private var addPickerPresented = false
    @State private var renameTarget: SourceDefinition?
    @State private var draftName = ""
    @State private var relinkTarget: SourceDefinition?

    private var pdfSources: [SourceDefinition] {
        // `LayerPayload.isPDF` is G01's hook (LayerGraph.swift); match the
        // case directly here so this file doesn't depend on that edit.
        sceneStore.sources.filter {
            if case .pdf = $0.payload { return true }
            return false
        }
    }

    var body: some View {
        ForEach(pdfSources) { source in
            PDFSourceRowView(source: source,
                             onRename: {
                                 draftName = source.name
                                 renameTarget = source
                             },
                             onRelink: { relinkTarget = source },
                             onRemove: { remove(source) })
        }
        SettingsSection(footer: "Stream keeps a copy of the PDF in the project. After you add one, show it in a scene from the Add Layer menu. Turning the page changes it wherever the PDF is showing, including Program.") {
            if pdfSources.isEmpty {
                SettingsEmptyRow("No PDFs yet.")
            }
            addRow
        }
    }

    /// The row that adds a document. It is always on the page, so it also
    /// carries the file pickers and the rename alert every source opens.
    private var addRow: some View {
        LabeledContent {
            Button("Choose File…") { addPickerPresented = true }
                .accessibilityLabel("Add PDF")
        } label: {
            SettingsRowLabel(title: "Add PDF", subtitle: "A document, or a slide deck exported as a PDF.")
        }
        .fileImporter(isPresented: $addPickerPresented,
                      allowedContentTypes: [.pdf]) { result in
            guard case .success(let url) = result else { return }
            Task { await addSource(forPickedFile: url) }
        }
        .fileImporter(isPresented: relinkPresented,
                      allowedContentTypes: [.pdf]) { result in
            guard let relinkTarget, case .success(let url) = result,
                  case .pdf(let payload) = relinkTarget.payload,
                  let identifier = payload.assetIdentifier,
                  let assetID = UUID(uuidString: identifier) else { return }
            // Relink keeps the source (and its deck state) and replaces the
            // asset's CONTENT in place — page count/framing re-clamp when the
            // new document loads (`PDFDeckStore.notePageCount`).
            Task { await dispatcher.assetLibrary.replace(AssetID(assetID),
                                                         with: url,
                                                         mode: .copy) }
            self.relinkTarget = nil
        }
        .alert("Rename Source", isPresented: renamePresented) {
            TextField("Name", text: $draftName)
            Button("Rename") {
                if let renameTarget {
                    let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        sceneStore.renameSource(renameTarget.id, to: trimmed)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// Import gate (the G09 pattern): probe BEFORE registering, so an
    /// unreadable/locked/empty document is an explicit rejection at the pick,
    /// never a source that errors on program.
    private func addSource(forPickedFile url: URL) async {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard case .success = PDFSourceClassifier.probe(url: url) else { return }
        // Project copy: packaging the project retains the document bytes.
        guard let asset = await dispatcher.assetLibrary.importFile(at: url, mode: .copy)
        else { return }
        let source = sceneStore.addSource(SourceDefinition(
            name: url.deletingPathExtension().lastPathComponent,
            payload: .pdf(PDFSourcePayload(assetIdentifier: asset.id.rawValue.uuidString,
                                           page: 0))))
        dispatcher.assetLibrary.noteUsage(of: asset.id,
                                          from: Self.usageSite(for: source.id))
    }

    private func remove(_ source: SourceDefinition) {
        dispatcher.assetLibrary.clearUsage(site: Self.usageSite(for: source.id))
        dispatcher.pdfDecks.removeDeck(for: source.id)
        sceneStore.removeSource(source.id)
    }

    /// The P03 usage site key for a registry source (the panel's "Used by"
    /// list and in-use removal warning read these).
    static func usageSite(for id: SourceDefinitionID) -> String {
        "pdfSource/\(id.rawValue.uuidString)"
    }

    private var relinkPresented: Binding<Bool> {
        Binding(
            get: { relinkTarget != nil },
            set: { if !$0 { relinkTarget = nil } })
    }

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }
}

/// One PDF source's section: the document and its state, page navigation
/// (prev/next, jump slider, "X of N"), the thumbnail strip, the framing
/// picker, and the actions on the source itself.
private struct PDFSourceRowView: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    let source: SourceDefinition
    let onRename: () -> Void
    let onRelink: () -> Void
    let onRemove: () -> Void

    @StateObject private var thumbnails = PDFThumbnailModel()

    private var payload: PDFSourcePayload? {
        guard case .pdf(let payload) = source.payload else { return nil }
        return payload
    }

    private var deckState: DeckPageState {
        dispatcher.pdfDecks.state(for: source.id, fallbackPage: payload?.page ?? 0)
    }

    /// The page count the UI trusts: the engine's report once loaded, else
    /// the thumbnail model's probe (so "X of N" shows before the pool has
    /// demanded the source).
    private var pageCount: Int {
        dispatcher.pdfDecks.pageCount(for: source.id) ?? thumbnails.pageCount
    }

    private var currentPage: Int {
        deckState.clampedPage(pageCount: pageCount > 0 ? pageCount : nil)
    }

    /// The asset library can no longer reach the document's file.
    private var documentIsMissing: Bool {
        guard let identifier = payload?.assetIdentifier,
              let uuid = UUID(uuidString: identifier) else { return false }
        return dispatcher.assetLibrary.availability(of: AssetID(uuid)).missingReason != nil
    }

    var body: some View {
        SettingsSection(source.name) {
            documentRow
            if documentIsMissing {
                SettingsNotice("This document is unavailable. Replace it here, or relink it in Assets.")
            }
            LabeledContent("Page") {
                pageNavigator
            }
            if pageCount > 1 {
                thumbnailStrip
            }
            Picker("Framing", selection: framingBinding) {
                ForEach(DeckFraming.allCases, id: \.self) { framing in
                    Text(framing.displayName).tag(framing)
                }
            }
            HStack {
                Spacer()
                Button("Rename…", action: onRename)
                    .accessibilityLabel("Rename \(source.name)")
                Button("Remove", role: .destructive, action: onRemove)
                    .accessibilityLabel("Remove \(source.name)")
            }
        }
    }

    // MARK: - Document

    /// The document's file and state, with Replace. The one row that is
    /// always in the section, so it also loads the thumbnails.
    private var documentRow: some View {
        LabeledContent {
            Button("Replace…", action: onRelink)
                .help("Choose a different PDF. The source keeps its name and its place in your scenes.")
                .accessibilityLabel("Replace the document for \(source.name)")
        } label: {
            SettingsRowLabel(title: fileSummary, subtitle: stateSummary,
                             systemImage: "doc.fill", tint: .orange)
        }
        .contextMenu {
            Button("Rename…", action: onRename)
            Button("Replace Document…", action: onRelink)
            Divider()
            Button("Remove Source", role: .destructive, action: onRemove)
        }
        .task(id: payload?.assetIdentifier) {
            if let identifier = payload?.assetIdentifier {
                await thumbnails.load(assetIdentifier: identifier,
                                      assetLibrary: dispatcher.assetLibrary)
                if thumbnails.pageCount > 0 {
                    dispatcher.pdfDecks.notePageCount(thumbnails.pageCount, for: source.id)
                }
            }
        }
    }

    private var fileSummary: String {
        if let identifier = payload?.assetIdentifier,
           let uuid = UUID(uuidString: identifier),
           let asset = dispatcher.assetLibrary.asset(withID: AssetID(uuid)) {
            return asset.fileName
        }
        return "No Document Linked"
    }

    /// The line under the document's name.
    private var stateSummary: String {
        if documentIsMissing { return "Unavailable" }
        if pageCount > 0 { return pageCount == 1 ? "1 page" : "\(pageCount) pages" }
        return "Not loaded yet"
    }

    // MARK: - Navigation

    /// Previous and next around the jump slider, then where the deck is.
    private var pageNavigator: some View {
        HStack(spacing: 8) {
            Button {
                dispatcher.execute(.pdfPreviousPage(source.id))
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!dispatcher.canExecute(.pdfPreviousPage(source.id)) || currentPage <= 0)
            .help("Previous page")
            .accessibilityLabel("Previous page in \(source.name)")
            if pageCount > 1 {
                Slider(value: pageBinding, in: 1...Double(pageCount), step: 1)
                    .frame(minWidth: 120, maxWidth: 220)
                    .accessibilityLabel("\(source.name) document page")
                    .accessibilityValue("Page \(currentPage + 1) of \(pageCount)")
            }
            Button {
                dispatcher.execute(.pdfNextPage(source.id))
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!dispatcher.canExecute(.pdfNextPage(source.id))
                      || (pageCount > 0 && currentPage >= pageCount - 1))
            .help("Next page")
            .accessibilityLabel("Next page in \(source.name)")
            if pageCount > 1 {
                Text("\(String(currentPage + 1)) of \(String(pageCount))")
                    .monospacedDigit()
                    .foregroundStyle(.studioSecondary)
                    .frame(minWidth: 56, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: - Thumbnails

    /// Low-res per-page thumbnails (PDFKit at 120 pt wide). Tapping a
    /// thumbnail jumps to that page through the dispatcher — the same
    /// program-aware command the buttons and keyboard fire.
    @ViewBuilder
    private var thumbnailStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(rows: [GridItem(.fixed(72))], spacing: 6) {
                ForEach(0..<pageCount, id: \.self) { index in
                    Button {
                        dispatcher.execute(.pdfGoToPage(source.id, page: index))
                    } label: {
                        thumbnailCell(index)
                    }
                    .buttonStyle(.plain)
                    .help("Go to page \(index + 1)")
                    .accessibilityLabel("\(source.name), go to page \(index + 1)")
                    .accessibilityValue(index == currentPage ? "Current page" : "")
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 80)
    }

    @ViewBuilder
    private func thumbnailCell(_ index: Int) -> some View {
        ZStack {
            if let image = thumbnails.thumbnails[index] {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Text("\(index + 1)")
                            .studioTextStyle(.caption2)
                            .foregroundStyle(.tertiary)
                    }
            }
        }
        .frame(width: 56, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .stroke(index == currentPage ? Color.accentColor : Color.clear,
                        lineWidth: 2)
        }
    }

    // MARK: - Bindings

    /// The jump slider is 1-based for display; the command takes 0-based.
    private var pageBinding: Binding<Double> {
        Binding(
            get: { Double(currentPage + 1) },
            set: { dispatcher.execute(.pdfGoToPage(source.id, page: Int($0) - 1)) })
    }

    private var framingBinding: Binding<DeckFraming> {
        Binding(
            get: { deckState.framing },
            set: { dispatcher.execute(.pdfSetFraming(source.id, framing: $0)) })
    }
}

/// Loads a source's document and renders its low-res page thumbnails.
/// Rendering runs off the main actor (PDFKit's CG-level thumbnail API); the
/// published images land back on main. The P03 access grant is held for the
/// render's duration.
@MainActor
private final class PDFThumbnailModel: ObservableObject {
    @Published private(set) var thumbnails: [Int: NSImage] = [:]
    @Published private(set) var pageCount = 0

    private var loadTask: Task<(Int, [Int: NSImage]), Never>?
    private var generation = 0

    func load(assetIdentifier: String, assetLibrary: AssetLibraryStore) async {
        loadTask?.cancel()
        generation += 1
        let generation = generation
        guard let uuid = UUID(uuidString: assetIdentifier),
              let access = assetLibrary.access(for: AssetID(uuid)),
              access.isAccessible else {
            thumbnails = [:]
            pageCount = 0
            return
        }
        let url = access.url
        // PDFKitPlatformImage is NSImage on macOS — the thumbnail API returns
        // immutable platform images, safe to hand across the actor hop.
        let task = Task.detached(priority: .utility) {
                () -> (Int, [Int: NSImage]) in
            guard let document = PDFDocument(url: url) else { return (0, [:]) }
            var images: [Int: NSImage] = [:]
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index) else { continue }
                let image = page.thumbnail(of: CGSize(width: 120, height: 160),
                                           for: .mediaBox)
                images[index] = image
            }
            return (document.pageCount, images)
        }
        loadTask = task
        let (count, images) = await task.value
        // A superseding load owns the publication now.
        guard generation == self.generation else { return }
        pageCount = count
        thumbnails = images
        // The grant releases with the token once rendering is done.
        _ = access
    }
}
