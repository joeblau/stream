import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The S02 scene browser (issue #70): the studio window's scenes column,
/// upgraded from a flat list into an organizer —
///
///     ┌──────────────────────────────┐
///     │ ● ● ●  [sidebar]         [+] │  ← window toolbar: add scene / folder
///     │ Scenes            [list|grid]│
///     │ ⌕ Search scenes              │
///     │ ▾ Intros                2    │  ← folder (collapse, rename, drop)
///     │   ▓▓ Cold Open               │
///     │   ▓▓ Host Cam  🔒            │
///     │ ▾ Breaks                1    │
///     └──────────────────────────────┘
///
/// Features: composited scene thumbnails,
/// folders (create, rename, collapse, drag scenes in/out), drag-to-reorder,
/// locks (locked scenes reject rename/delete/reorder/edits with a dispatcher
/// rejection), and search. List and thumbnail-grid modes persist via
/// `@AppStorage`; folder collapse/order/locks persist in `SceneStore`'s
/// browser document. Every action routes through the W05 dispatcher; the
/// accessible scene status reads `StudioState`.
struct SceneBrowserView: View {
    var openLayerEditor: () -> Void
    var openProperties: () -> Void
    var importImage: (URL, SceneID) async -> Void
    @State private var expandedScenes: Set<SceneID> = []
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var controller: StreamController

    @EnvironmentObject private var previewProgram: PreviewProgramModel
    @Environment(\.studioReduceMotion) private var reduceMotion
    @Namespace private var browserModeSelection
    @StateObject private var thumbnails = SceneThumbnailStore()
    @AppStorage("studio.sceneBrowser.gridMode") private var gridMode = true
    @State private var searchText = ""
    @State private var renameTarget: RenameTarget?
    @State private var draftName = ""
    /// Folder header currently under a drag (drop highlight).
    @State private var targetedFolderID: SceneFolderID?
    @State private var gridColumnCount = 1
    @FocusState private var focusedSceneID: SceneID?
    @FocusState private var focusedModeGrid: Bool?

    private enum RenameTarget: Identifiable {
        case scene(Scene)
        case folder(SceneFolder)

        var id: String {
            switch self {
            case .scene(let scene): return "scene:\(scene.id.rawValue.uuidString)"
            case .folder(let folder): return "folder:\(folder.id.rawValue.uuidString)"
            }
        }
        var title: String {
            switch self {
            case .scene: return "Rename Scene"
            case .folder: return "Rename Folder"
            }
        }
        var name: String {
            switch self {
            case .scene(let scene): return scene.name
            case .folder(let folder): return folder.name
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            GeometryReader { geometry in
                let width = max(0, geometry.size.width - 24)
                let columnCount = gridMode ? max(1, Int((width + 10) / 142)) : 1
                let cardWidth = (width - 10 * CGFloat(columnCount - 1)) / CGFloat(columnCount)
                sceneContent(itemHeight: gridMode ? cardWidth * 9 / 16 : 48)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.38, extraBounce: 0), value: gridMode)
                    .onChange(of: columnCount, initial: true) { _, count in
                        gridColumnCount = count
                    }
            }
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], action: handleSceneArrowKey)
        .alert(renameTarget?.title ?? "Rename", isPresented: renameBinding) {
            TextField("Name", text: $draftName)
            Button("Rename") { commitRename() }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: thumbnailRequest) {
            let request = thumbnailRequest
            let frames = controller.sceneThumbnailFrames()
            while !Task.isCancelled {
                await thumbnails.refresh(request, frames: frames)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    // MARK: - Header / search / footer

    private var header: some View {
        HStack {
            StudioSectionHeading(title: "Scenes", systemImage: "rectangle.stack")
            Spacer()
            HStack(spacing: 0) {
                modeButton(grid: false)
                modeButton(grid: true)
            }
            .padding(2)
            .background { StudioGlassBackdrop(shape: Capsule()) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Browser mode")
        }
        .padding(.horizontal, StudioChromeMetrics.sectionInset)
        .frame(minHeight: StudioChromeMetrics.columnHeaderHeight)
    }

    private func modeButton(grid: Bool) -> some View {
        let selected = gridMode == grid
        let title = grid ? "Scene thumbnails" : "Scene list"
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.38, extraBounce: 0)) {
                gridMode = grid
            }
        } label: {
            Image(systemName: grid ? "square.grid.2x2" : "list.bullet")
                .frame(width: 36, height: 26)
                .studioSegment(selected: selected, in: browserModeSelection)
        }
        .buttonStyle(.plain)
        .focused($focusedModeGrid, equals: grid)
        .focusEffectDisabled(true)
        .studioKeyboardFocusRing(isFocused: focusedModeGrid == grid, cornerRadius: 13, onAccent: selected)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .help(title)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.studioSecondary)
            TextField("Search scenes", text: $searchText)
                .textFieldStyle(.plain)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.studioSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear scene search")
            }
        }
        .studioTextStyle(.callout)
        .studioGlassField()
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    private func folderHeader(_ folder: SceneFolder, memberCount: Int) -> some View {
        HStack(spacing: 6) {
            Button {
                dispatcher.execute(.setSceneFolderCollapsed(folder.id,
                                                            collapsed: !folder.isCollapsed))
            } label: {
                Image(systemName: folder.isCollapsed ? "chevron.right" : "chevron.down")
                    .studioTextStyle(.caption, weight: .semibold)
                    .foregroundStyle(.studioSecondary)
                    .frame(width: 12)
            }
            .buttonStyle(.plain)
            .help(folder.isCollapsed ? "Expand folder" : "Collapse folder")
            .accessibilityLabel("\(folder.isCollapsed ? "Expand" : "Collapse") scene folder \(folder.name)")
            .accessibilityValue(folder.isCollapsed ? "Collapsed" : "Expanded")
            Image(systemName: "folder.fill")
                .foregroundStyle(Color.accentColor)
            Text(folder.name)
                .studioTextStyle(.callout, weight: .semibold)
                .lineLimit(1)
            Text("\(memberCount)")
                .studioTextStyle(.caption)
                .foregroundStyle(.studioSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.07), in: Capsule())
            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(targetedFolderID == folder.id
                    ? Color.accentColor.opacity(0.18)
                    : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onDrop(of: [UTType.plainText],
                delegate: FolderDropDelegate(
                    folderID: folder.id,
                    dispatcher: dispatcher,
                    isTargeted: Binding(
                        get: { targetedFolderID == folder.id },
                        set: { targetedFolderID = $0 ? folder.id : nil })))
        .contextMenu { folderContextMenu(folder) }
    }

    private var columns: [GridItem] {
        gridMode ? [GridItem(.adaptive(minimum: 132), spacing: 10)] : [GridItem(.flexible())]
    }

    /// Grid layout groups consecutive top-level scenes into one grid, with
    /// each folder as its own headed section.
    private enum GridSection: Identifiable {
        case scenes([Scene])
        case folder(SceneFolder, [Scene])

        var id: String {
            switch self {
            case .scenes(let scenes):
                return "unfiled:\(scenes.first?.id.rawValue.uuidString ?? "empty"):\(scenes.count)"
            case .folder(let folder, _):
                return "folder:\(folder.id.rawValue.uuidString)"
            }
        }
    }

    private var gridSections: [GridSection] {
        var sections: [GridSection] = []
        var unfiled: [Scene] = []
        for row in sceneStore.browserRows {
            switch row {
            case .scene(let scene):
                unfiled.append(scene)
            case .folder(let folder):
                if !unfiled.isEmpty {
                    sections.append(.scenes(unfiled))
                    unfiled = []
                }
                sections.append(.folder(folder, sceneStore.members(of: folder.id)))
            }
        }
        if !unfiled.isEmpty {
            sections.append(.scenes(unfiled))
        }
        return sections
    }

    private func sceneContent(itemHeight: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if searchText.isEmpty {
                    ForEach(gridSections) { section in
                        switch section {
                        case .scenes(let scenes):
                            LazyVGrid(columns: columns, spacing: gridMode ? 12 : 6) {
                                ForEach(scenes) { sceneItem($0, height: itemHeight) }
                            }
                        case .folder(let folder, let members):
                            VStack(alignment: .leading, spacing: 6) {
                                folderHeader(folder, memberCount: members.count)
                                if !folder.isCollapsed {
                                    LazyVGrid(columns: columns, spacing: gridMode ? 12 : 6) {
                                        ForEach(members) { sceneItem($0, height: itemHeight) }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    LazyVGrid(columns: columns, spacing: gridMode ? 12 : 6) {
                        ForEach(filteredScenes) { sceneItem($0, height: itemHeight) }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay {
            if !searchText.isEmpty, filteredScenes.isEmpty {
                StudioEmptyState(title: "No matching scenes", systemImage: "magnifyingglass",
                                 detail: "Try a different scene name.") {
                    Button("Clear Search") { searchText = "" }.studioGlassAction()
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(gridMode ? "Scene thumbnails" : "Scene list")
        .accessibilityIdentifier("studio.sceneBrowser.scenes")
    }

    private func sceneItem(_ scene: Scene, height: CGFloat) -> some View {
        let expanded = expandedScenes.contains(scene.id)
        let currentScene = previewProgram.stagedScene?.id == scene.id ? previewProgram.stagedScene ?? scene : scene
        return VStack(alignment: .leading, spacing: 6) {
            scenePreview(scene, height: height)
                .overlay(alignment: gridMode ? .bottomTrailing : .trailing) {
                    Button {
                        toggleExpanded(scene.id)
                    } label: {
                        Image(systemName: "chevron.down")
                            .studioTextStyle(.caption, weight: .bold)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                            .frame(width: 26, height: 26)
                            .studioInteractiveGlass(in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(scene.name)")
                    .padding(7)
                }
            if expanded {
                SceneDisclosureDetails(scene: currentScene, importImage: importImage) {
                    sceneContextMenu(scene)
                    Divider()
                    Button("Layer Editor…", systemImage: "square.3.layers.3d", action: openLayerEditor)
                        .disabled(previewProgram.stagedScene?.id != scene.id)
                    Button("Properties…", systemImage: "slider.horizontal.3", action: openProperties)
                        .disabled(previewProgram.stagedScene?.id != scene.id)
                }
            }
        }
    }

    private func scenePreview(_ scene: Scene, height: CGFloat) -> some View {
        let folderID = sceneStore.sceneMembership[scene.id]
        let isSelected = sceneStore.selectedID == scene.id
        let radius = gridMode ? StudioChromeMetrics.sectionRadius : StudioChromeMetrics.cardRadius
        let cardShape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return SceneSelectionButton(name: scene.name, isSelected: isSelected,
                                    status: sceneAccessibilityStatus(scene), action: {
            dispatcher.execute(.selectScene(scene.id))
        }) {
            Color.clear
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .overlay {
                    GeometryReader { geometry in
                        let size = geometry.size
                        let thumbnailSize = gridMode ? size : CGSize(width: 60, height: 34)
                        let thumbnailShape = RoundedRectangle(
                            cornerRadius: gridMode ? radius : 7, style: .continuous)
                        Color.black
                            .overlay { thumbnailContent(for: scene, mode: .fill) }
                            .overlay(alignment: .bottom) {
                                if gridMode {
                                    LinearGradient(colors: [.clear, .black.opacity(0.85)],
                                                   startPoint: .top, endPoint: .bottom)
                                        .frame(height: min(58, size.height))
                                }
                            }
                            .frame(width: thumbnailSize.width, height: thumbnailSize.height)
                            .clipShape(thumbnailShape)
                            .offset(x: gridMode ? 0 : 6, y: (size.height - thumbnailSize.height) / 2)
                    }
                }
                .overlay(alignment: gridMode ? .bottomLeading : .leading) {
                    HStack(spacing: 4) {
                        if sceneStore.isLocked(scene.id) { Image(systemName: "lock.fill") }
                        Text(scene.name).lineLimit(1)
                    }
                    .studioTextStyle(.callout, weight: isSelected || gridMode ? .semibold : .regular)
                    .foregroundStyle(gridMode ? Color.white : Color.primary)
                    .frame(minHeight: gridMode ? 40 : 0)
                    .padding(.leading, gridMode ? 12 : 76)
                    .padding(.trailing, 40)
                }
                .background {
                    if !gridMode {
                        StudioCardSurface(tint: isSelected ? Color.accentColor.opacity(0.14) : .clear, radius: radius)
                    }
                }
                .overlay {
                    if isSelected {
                        cardShape.strokeBorder(Color.accentColor, lineWidth: gridMode ? 2.5 : 1.5)
                    }
                }
                .contentShape(cardShape)
        }
        .focused($focusedSceneID, equals: scene.id)
        .focusEffectDisabled(true)
        .studioKeyboardFocusRing(isFocused: focusedSceneID == scene.id, cornerRadius: radius, onAccent: isSelected)
        .accessibilityActions {
            sceneReorderingActions(scene)
            Button(expandedScenes.contains(scene.id) ? "Collapse layers for \(scene.name)" : "Expand layers for \(scene.name)") {
                toggleExpanded(scene.id)
            }
        }
        .onDrag {
            NSItemProvider(object: scene.id.rawValue.uuidString as NSString)
        }
        .onDrop(of: [UTType.plainText],
                delegate: SceneRowDropDelegate(
                    targetSceneID: scene.id,
                    folderID: folderID,
                    siblings: siblings(inFolder: folderID),
                    rowHeight: height,
                    dispatcher: dispatcher))
        .contextMenu { sceneContextMenu(scene) }
    }

    private func sceneAccessibilityStatus(_ scene: Scene) -> String {
        var status: [String] = []
        if dispatcher.state.stagedSceneID == scene.id { status.append("Preview") }
        if dispatcher.state.programSceneID == scene.id { status.append("Program") }
        if dispatcher.state.stagedSceneID == scene.id, dispatcher.state.hasPendingStagedEdits {
            status.append("Unpublished changes")
        }
        if sceneStore.isLocked(scene.id) { status.append("Locked") }
        return status.joined(separator: ", ")
    }

    // MARK: - Rows: shared pieces

    /// Cached thumbnail, or a dark placeholder carrying the layout icon
    /// while the off-main render is in flight.
    @ViewBuilder
    private func thumbnailContent(for scene: Scene, mode: ContentMode) -> some View {
        if let image = thumbnails.images[scene.id] {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: mode)
        } else {
            Color.black.opacity(0.55)
                .overlay {
                    Image(systemName: layoutIcon(for: scene))
                        .foregroundStyle(.studioSecondary)
                }
        }
    }

    private func layoutIcon(for scene: Scene) -> String {
        switch scene.layout {
        case .cameraSolo: return "person.fill"
        case .screenSolo: return "display"
        case .screenPlusCam: return "rectangle.inset.bottomright.filled"
        }
    }

    // MARK: - Context menus

    @ViewBuilder
    private func sceneContextMenu(_ scene: Scene) -> some View {
        let locked = sceneStore.isLocked(scene.id)
        Button("Rename…", systemImage: "pencil") {
            beginRename(.scene(scene))
        }
        .disabled(locked)
        Button("Duplicate", systemImage: "plus.square.on.square") {
            dispatcher.execute(.duplicateScene(scene.id))
        }
        Button(locked ? "Unlock" : "Lock", systemImage: locked ? "lock.open" : "lock") {
            dispatcher.execute(.setSceneLocked(scene.id, locked: !locked))
        }
        Divider()
        Button("Move Earlier", systemImage: "arrow.up") { moveScene(scene.id, direction: .earlier) }
            .disabled(!canMoveScene(scene.id, direction: .earlier))
        Button("Move Later", systemImage: "arrow.down") { moveScene(scene.id, direction: .later) }
            .disabled(!canMoveScene(scene.id, direction: .later))
        Divider()
        Menu("Move to Folder", systemImage: "folder") {
            ForEach(sceneStore.folders) { folder in
                Button(folder.name) {
                    dispatcher.execute(.moveScene(scene.id, toFolder: folder.id, before: nil))
                }
                .disabled(sceneStore.sceneMembership[scene.id] == folder.id)
            }
            if !sceneStore.folders.isEmpty {
                Divider()
            }
            Button("New Folder", systemImage: "folder.badge.plus") {
                dispatcher.execute(.addSceneFolder(named: nil))
                if let folder = sceneStore.folders.last {
                    dispatcher.execute(.moveScene(scene.id, toFolder: folder.id, before: nil))
                }
            }
        }
        .disabled(locked)
        if sceneStore.sceneMembership[scene.id] != nil {
            Button("Remove from Folder", systemImage: "folder.badge.minus") {
                dispatcher.execute(.moveScene(scene.id, toFolder: nil, before: nil))
            }
            .disabled(locked)
        }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) {
            dispatcher.execute(.deleteScene(scene.id))
        }
        .disabled(sceneStore.scenes.count <= 1 || locked)
    }

    @ViewBuilder
    private func folderContextMenu(_ folder: SceneFolder) -> some View {
        Button("Rename Folder…", systemImage: "pencil") {
            beginRename(.folder(folder))
        }
        Button(folder.isCollapsed ? "Expand" : "Collapse", systemImage: folder.isCollapsed ? "chevron.down" : "chevron.up") {
            dispatcher.execute(.setSceneFolderCollapsed(folder.id,
                                                        collapsed: !folder.isCollapsed))
        }
        Divider()
        Button("Delete Folder (Scenes Are Kept)", systemImage: "trash", role: .destructive) {
            dispatcher.execute(.deleteSceneFolder(folder.id))
        }
    }

    // MARK: - Helpers

    private func toggleExpanded(_ id: SceneID) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
            if expandedScenes.contains(id) { expandedScenes.remove(id) } else { expandedScenes.insert(id) }
        }
    }

    private func visibleSceneRows(columns: Int) -> [[Scene]] {
        let step = max(1, columns)
        func chunk(_ scenes: [Scene]) -> [[Scene]] {
            stride(from: 0, to: scenes.count, by: step).map { start in
                Array(scenes[start..<min(start + step, scenes.count)])
            }
        }
        if !searchText.isEmpty {
            return chunk(filteredScenes)
        }
        return gridSections.flatMap { section -> [[Scene]] in
            switch section {
            case .scenes(let scenes): return chunk(scenes)
            case .folder(let folder, let members): return folder.isCollapsed ? [] : chunk(members)
            }
        }
    }

    private func handleSceneArrowKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty,
              renameTarget == nil else { return .ignored }
        if let responder = NSApp.keyWindow?.firstResponder ?? NSApp.mainWindow?.firstResponder,
           (responder as? NSTextView)?.isEditable == true || responder is NSTextField {
            return .ignored
        }
        let isHorizontal = press.key == .leftArrow || press.key == .rightArrow
        if isHorizontal && !gridMode { return .ignored }

        let columns = gridMode ? max(1, gridColumnCount) : 1
        let rows = visibleSceneRows(columns: columns)
        let flat = rows.flatMap { $0 }
        guard !flat.isEmpty else { return .ignored }

        let anchorID = focusedSceneID ?? sceneStore.selectedID
        let target: Scene?
        switch press.key {
        case .leftArrow, .rightArrow:
            guard let index = flat.firstIndex(where: { $0.id == anchorID }) else { return .ignored }
            let next = index + (press.key == .leftArrow ? -1 : 1)
            target = flat.indices.contains(next) ? flat[next] : nil
        case .upArrow, .downArrow:
            if columns == 1 {
                guard let index = flat.firstIndex(where: { $0.id == anchorID }) else { return .ignored }
                let next = index + (press.key == .upArrow ? -1 : 1)
                target = flat.indices.contains(next) ? flat[next] : nil
            } else {
                var currentRow: Int?
                var currentCol: Int?
                for (r, row) in rows.enumerated() {
                    if let c = row.firstIndex(where: { $0.id == anchorID }) {
                        currentRow = r; currentCol = c; break
                    }
                }
                guard let r = currentRow, let c = currentCol else { return .ignored }
                let nextRow = r + (press.key == .upArrow ? -1 : 1)
                guard rows.indices.contains(nextRow), !rows[nextRow].isEmpty else { return .ignored }
                target = rows[nextRow][min(c, rows[nextRow].count - 1)]
            }
        default:
            target = nil
        }
        guard let target else { return .ignored }
        dispatcher.execute(.selectScene(target.id))
        if focusedSceneID != nil {
            focusedSceneID = target.id
        }
        return .handled
    }

    @ViewBuilder
    private func sceneReorderingActions(_ scene: Scene) -> some View {
        if canMoveScene(scene.id, direction: .earlier) {
            Button("Move scene \(scene.name) earlier") { moveScene(scene.id, direction: .earlier) }
        }
        if canMoveScene(scene.id, direction: .later) {
            Button("Move scene \(scene.name) later") { moveScene(scene.id, direction: .later) }
        }
    }

    private func canMoveScene(_ id: SceneID, direction: SceneBrowserReordering.Direction) -> Bool {
        SceneBrowserReordering.canMove(id, direction: direction, in: sceneStore, dispatcher: dispatcher)
    }

    private func moveScene(_ id: SceneID, direction: SceneBrowserReordering.Direction) {
        SceneBrowserReordering.move(id, direction: direction, in: sceneStore, dispatcher: dispatcher)
    }

    private var filteredScenes: [Scene] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sceneStore.scenes }
        return sceneStore.scenes.filter {
            $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    /// The display-ordered scenes of one container (a folder, or the top
    /// level) — the sibling list a drag reorders within.
    private func siblings(inFolder folderID: SceneFolderID?) -> [Scene] {
        if let folderID {
            return sceneStore.members(of: folderID)
        }
        return sceneStore.unfiledScenes
    }

    private var thumbnailRequest: SceneThumbnailRequest {
        let staged = previewProgram.stagedScene
        return SceneThumbnailRequest(scenes: sceneStore.scenes.map { scene in
            if let staged, staged.id == scene.id { return staged }
            return scene
        }, canvasSize: controller.activeProfile.canvasSize)
    }

    private var renameBinding: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })
    }

    private func beginRename(_ target: RenameTarget) {
        draftName = target.name
        renameTarget = target
    }

    private func commitRename() {
        switch renameTarget {
        case .scene(let scene):
            dispatcher.execute(.renameScene(scene.id, to: draftName))
        case .folder(let folder):
            dispatcher.execute(.renameSceneFolder(folder.id, to: draftName))
        case nil:
            break
        }
    }
}

// MARK: - Drag & drop

/// Drop target for one scene row/card: drops land in the target's container
/// (its folder, or the top level), positioned before the target (top half of
/// the row) or after it (bottom half). Locked scenes reject the move in the
/// dispatcher, surfacing the standard rejection notice.
private struct SceneRowDropDelegate: DropDelegate {
    let targetSceneID: SceneID
    /// The container the target row sits in (nil = top level).
    let folderID: SceneFolderID?
    /// Display-ordered scenes of that container.
    let siblings: [Scene]
    /// Row height used to split before/after at the midpoint.
    let rowHeight: CGFloat
    let dispatcher: StudioCommandDispatcher

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.plainText.identifier])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [UTType.plainText]).first else { return false }
        let after = info.location.y > rowHeight / 2
        let anchor: SceneID?
        if !after {
            anchor = targetSceneID
        } else if let index = siblings.firstIndex(where: { $0.id == targetSceneID }),
                  index + 1 < siblings.count {
            anchor = siblings[index + 1].id
        } else {
            anchor = nil   // dropped past the last sibling: end of the container
        }
        let folderID = self.folderID
        let dispatcher = self.dispatcher
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String,
                  let uuid = UUID(uuidString: raw) else { return }
            let sceneID = SceneID(uuid)
            Task { @MainActor in
                guard sceneID != targetSceneID else { return }
                dispatcher.execute(.moveScene(sceneID, toFolder: folderID, before: anchor))
            }
        }
        return true
    }
}

/// Drop target for a folder header: files the dragged scene at the end of
/// the folder (or reorders it there when already a member). Tracks its own
/// highlight through `isTargeted` (the `onDrop(of:isTargeted:delegate:)`
/// overload isn't available on the macOS 14 SDK).
private struct FolderDropDelegate: DropDelegate {
    let folderID: SceneFolderID
    let dispatcher: StudioCommandDispatcher
    let isTargeted: Binding<Bool>

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.plainText.identifier])
    }

    func dropEntered(info: DropInfo) {
        isTargeted.wrappedValue = true
    }

    func dropExited(info: DropInfo) {
        isTargeted.wrappedValue = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted.wrappedValue = false
        guard let provider = info.itemProviders(for: [UTType.plainText]).first else { return false }
        let folderID = self.folderID
        let dispatcher = self.dispatcher
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String,
                  let uuid = UUID(uuidString: raw) else { return }
            let sceneID = SceneID(uuid)
            Task { @MainActor in
                dispatcher.execute(.moveScene(sceneID, toFolder: folderID, before: nil))
            }
        }
        return true
    }
}
