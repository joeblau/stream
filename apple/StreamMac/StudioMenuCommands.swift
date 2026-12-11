import Combine
import StreamCore
import SwiftUI

/// What the menu bar shows, published only when it changes.
///
/// The dispatcher republishes on every preview frame (its state refresh follows
/// the controller's published preview/program images). Menus that observed it
/// directly rebuilt the whole menu bar about 30 times a second, so an open menu
/// flickered under the pointer. Menus observe this instead.
@MainActor final class StudioMenuState: ObservableObject {
    struct Values: Equatable {
        var undoLabel: String?
        var redoLabel: String?
        var canUndo = false
        var canRedo = false
        var settingsPresented = false
        var annotations = AnnotationUIState.empty
        var annotationCommands: [Bool] = []
        var presentationTarget: SourceDefinitionID?
        var selectedSceneID: SceneID?
        var sceneMoves: [Bool] = []
    }
    @Published private(set) var values: Values
    private let read: @MainActor () -> Values
    private var observation: AnyCancellable?

    init(dispatcher: StudioCommandDispatcher, store: SceneStore) {
        read = { [weak dispatcher, weak store] in
            guard let dispatcher, let store else { return Values() }
            return Self.snapshot(dispatcher: dispatcher, store: store)
        }
        values = Self.snapshot(dispatcher: dispatcher, store: store)
        // objectWillChange fires before the change lands; read after the hop.
        observation = dispatcher.objectWillChange.merge(with: store.objectWillChange)
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.refresh() } }
    }
    func refresh() {
        let next = read()
        if next != values { values = next }
    }
    private static func snapshot(dispatcher: StudioCommandDispatcher, store: SceneStore) -> Values {
        let state = dispatcher.state
        let annotationCommands: [StudioCommand] = [.undoAnnotationStroke(in: nil), .redoAnnotationStroke(in: nil), .clearAnnotations(in: nil),
                                                   .setAnnotationVisibility(visible: true, in: nil), .setAnnotationsInProgram(true, in: nil)]
        return Values(undoLabel: state.undoLabel, redoLabel: state.redoLabel, canUndo: state.canUndo, canRedo: state.canRedo,
                      settingsPresented: state.settingsPresented, annotations: state.annotations,
                      annotationCommands: annotationCommands.map { dispatcher.canExecute($0) },
                      presentationTarget: dispatcher.presentationNavigationTarget(), selectedSceneID: store.selectedID,
                      sceneMoves: [SceneBrowserReordering.Direction.earlier, .later].map {
                          SceneBrowserReordering.canMove(store.selectedID, direction: $0, in: store, dispatcher: dispatcher)
                      })
    }
}

/// Edit › Undo/Redo, the app menu's settings items, and the Annotate and
/// Present menus. Everything they display comes from `StudioMenuState`;
/// actions still go through the dispatcher, which revalidates on execute.
struct StudioMenuCommands: Commands {
    @ObservedObject var menu: StudioMenuState
    let dispatcher: StudioCommandDispatcher
    let openSetupGuide: () -> Void
    let reinstallStreamDeckPlugin: () -> Void
    let canImportShowPackage: Bool
    let canExportShowPackage: Bool
    let importShowPackage: () -> Void
    let exportShowPackage: () -> Void
    let exportSelectedScene: () -> Void

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            Button("Import Show Package…", action: importShowPackage)
                .keyboardShortcut("o", modifiers: .command)
                .disabled(!canImportShowPackage)
            Button("Export Show Package…", action: exportShowPackage)
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!canExportShowPackage)
            Button("Export Selected Scene…", action: exportSelectedScene)
                .disabled(!canExportShowPackage || menu.values.selectedSceneID == nil)
        }
        // S12 (issue #75): undo/redo for scene edits, routed through the
        // dispatcher like every studio action. The labels name the edit
        // ⌘Z / ⇧⌘Z would apply ("Undo Move Layer").
        CommandGroup(replacing: .undoRedo) {
            Button(menu.values.undoLabel.map { "Undo \($0)" } ?? "Undo") {
                dispatcher.execute(.undo)
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!menu.values.canUndo)
            Button(menu.values.redoLabel.map { "Redo \($0)" } ?? "Redo") {
                dispatcher.execute(.redo)
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!menu.values.canRedo)
        }
        // The app menu and ⌘, open the same modal Settings window.
        CommandGroup(replacing: .appSettings) {
            Button(menu.values.settingsPresented ? "Close Settings" : "Settings…") {
                dispatcher.execute(menu.values.settingsPresented ? .closeSettings : .openSettings(nil))
            }
            .keyboardShortcut(",", modifiers: .command)
            Divider()
            // W06: re-run the first-run setup guide on demand.
            Button("Setup Guide…", action: openSetupGuide)
            Button("Reinstall Stream Deck Plugin…", action: reinstallStreamDeckPlugin)
        }
        // G11 (issue #117): the presentation annotation + live-demo
        // commands — every control the annotation toolbar has, with
        // hotkeys, routed through the dispatcher like every studio
        // action. State labels/checkmarks read the dispatcher's
        // published `StudioState.annotations` mirror.
        CommandMenu("Annotate") {
            let annotationState = menu.values.annotations
            let enabled = menu.values.annotationCommands.count == 5 ? menu.values.annotationCommands : Array(repeating: false, count: 5)
            Button {
                dispatcher.execute(.setAnnotationTool(nil))
            } label: {
                if annotationState.activeTool == nil {
                    Label("Selection Tool", systemImage: "checkmark")
                } else {
                    Text("Selection Tool")
                }
            }
            .keyboardShortcut("0", modifiers: [.command, .option])
            ForEach(AnnotationTool.allCases, id: \.self) { tool in
                Button {
                    dispatcher.execute(.setAnnotationTool(tool))
                } label: {
                    if annotationState.activeTool == tool {
                        Label("\(tool.displayName) Tool", systemImage: "checkmark")
                    } else {
                        Text("\(tool.displayName) Tool")
                    }
                }
                .keyboardShortcut(annotationToolShortcut(tool), modifiers: [.command, .option])
            }
            // Stroke color (session state on the annotation store).
            Menu("Color") {
                ForEach(Array(zip(AnnotationStore.palette, ["Red", "Orange", "Yellow", "Green", "Blue", "White"])), id: \.0) { hex, name in
                    Button {
                        dispatcher.annotations.colorHex = hex
                    } label: {
                        if annotationState.colorHex == hex {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
            }
            Divider()
            Button("Undo Annotation") {
                dispatcher.execute(.undoAnnotationStroke(in: nil))
            }
            .keyboardShortcut("z", modifiers: [.command, .option])
            .disabled(!enabled[0])
            Button("Redo Annotation") {
                dispatcher.execute(.redoAnnotationStroke(in: nil))
            }
            .keyboardShortcut("z", modifiers: [.command, .option, .shift])
            .disabled(!enabled[1])
            Button("Clear Annotations") {
                dispatcher.execute(.clearAnnotations(in: nil))
            }
            .keyboardShortcut("k", modifiers: [.command, .option])
            .disabled(!enabled[2])
            Divider()
            Toggle("Annotations Visible in Scene", isOn: Binding(
                get: { annotationState.stagedVisible },
                set: { dispatcher.execute(.setAnnotationVisibility(visible: $0, in: nil)) }))
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(!enabled[3])
            Toggle("Annotations in Program", isOn: Binding(
                get: { annotationState.stagedInProgram },
                set: { dispatcher.execute(.setAnnotationsInProgram($0, in: nil)) }))
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(!enabled[4])
        }
        // G06 (issue #113): presentation page navigation — next/previous
        // plus first/last jumps, routed through the dispatcher like every
        // studio action. The target resolves live
        // (`presentationNavigationTarget`): the selected layer's PDF
        // source, else the first visible PDF source in the staged scene.
        // Page state is shared per source, so these hotkeys move preview
        // AND program together and can never fork the two canvases.
        CommandMenu("Present") {
            let hasTarget = menu.values.presentationTarget != nil
            Button("Next Page") {
                if let target = dispatcher.presentationNavigationTarget() { dispatcher.execute(.pdfNextPage(target)) }
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(!hasTarget)
            Button("Previous Page") {
                if let target = dispatcher.presentationNavigationTarget() { dispatcher.execute(.pdfPreviousPage(target)) }
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(!hasTarget)
            Divider()
            Button("First Page") {
                if let target = dispatcher.presentationNavigationTarget() { dispatcher.execute(.pdfGoToPage(target, page: 0)) }
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(!hasTarget)
            Button("Last Page") {
                // Int.max clamps to the loaded page count in the store.
                if let target = dispatcher.presentationNavigationTarget() { dispatcher.execute(.pdfGoToPage(target, page: .max)) }
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!hasTarget)
        }
    }
}

/// G11 (issue #117): the ⌥⌘ digit for each annotation tool (⌥⌘0 returns to
/// the selection tool).
private func annotationToolShortcut(_ tool: AnnotationTool) -> KeyEquivalent {
    switch tool {
    case .pen: return "1"
    case .highlighter: return "2"
    case .pointer: return "3"
    }
}
