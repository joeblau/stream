import SwiftUI

/// The Macros settings group: the macro that is running (or how the last run
/// ended), then every macro as a row with its Run, Edit and Remove buttons.
/// Running goes through a sheet that lists the steps first; editing is a
/// sheet with one section per step.
struct ShowMacroPanelView: View {
    @ObservedObject var macros: ShowMacroController
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @State private var editing: ShowMacro?
    @State private var preview: ShowMacro?

    var body: some View {
        SettingsForm {
            SettingsPaneHeader(.macros)
            if macros.progress.phase != .idle {
                runSection
            }
            if let error = standaloneError {
                Section { SettingsNotice(error) }
            }
            macrosSection
        }
        .studioSheet(item: $editing) { macro in
            ShowMacroEditor(initial: macro,
                            isNew: !macros.document.macros.contains(where: { $0.id == macro.id }),
                            actions: dispatcher.catalogueActions(includeMacros: false)) { edited in
                var document = macros.document
                if let index = document.macros.firstIndex(where: { $0.id == edited.id }) { document.macros[index] = edited }
                else { document.macros.append(edited) }
                dispatcher.execute(.setShowMacros(document))
            }
        }
        .studioSheet(item: $preview) { macro in
            runSheet(for: macro)
        }
    }

    // MARK: - The run in progress, or the last one

    private var runSection: some View {
        let progress = macros.progress
        return SettingsSection(macros.isRunning ? "Running Now" : "Last Run") {
            if macros.isRunning {
                LabeledContent {
                    Button("Cancel Macro") { dispatcher.execute(.cancelMacro) }
                } label: {
                    SettingsRowLabel(title: runningName, subtitle: progress.message)
                }
                ProgressView(value: Double(progress.stepIndex), total: Double(max(1, progress.totalSteps)))
                    .accessibilityLabel("Macro progress")
                    .accessibilityValue("Step \(progress.stepIndex + 1) of \(progress.totalSteps)")
            } else {
                SettingsNotice(progress.message, kind: outcomeKind)
                    .accessibilityLabel(progress.message)
            }
            ForEach(Array(runNotes.enumerated()), id: \.offset) { _, note in
                SettingsNotice(note)
            }
        }
    }

    private var runningName: String {
        macros.document.macros.first { $0.id == macros.progress.macroID }?.name ?? "Macro"
    }

    private var outcomeKind: SettingsNotice.Kind {
        switch macros.progress.phase {
        case .finished: .success
        case .failed: .error
        case .idle, .running, .cancelled: .info
        }
    }

    /// Steps that failed along the way. The step that stopped the run is
    /// already the run's own message, so it isn't listed twice.
    private var runNotes: [String] {
        let progress = macros.progress
        return progress.notes.filter { macros.isRunning || $0 != progress.message }
    }

    /// The controller's last error, unless the run section is already
    /// showing that same sentence.
    private var standaloneError: String? {
        guard let error = macros.lastError else { return nil }
        let progress = macros.progress
        if progress.phase != .idle, progress.message == error || progress.notes.contains(error) {
            return nil
        }
        return error
    }

    // MARK: - The macros

    private var macrosSection: some View {
        SettingsSection("Macros", footer: macrosFooter) {
            if macros.document.macros.isEmpty {
                SettingsEmptyRow("No macros yet.")
            }
            ForEach(macros.document.macros) { macro in
                LabeledContent {
                    HStack(spacing: 8) {
                        Button("Run…") { preview = macro }
                            .accessibilityLabel("Preview and run \(macro.name)")
                        Button("Edit…") { editing = macro }
                            .disabled(macros.isRunning)
                            .accessibilityLabel("Edit \(macro.name)")
                        Button("Remove", role: .destructive) { remove(macro) }
                            .disabled(macros.isRunning)
                            .accessibilityLabel("Remove \(macro.name)")
                    }
                } label: {
                    SettingsRowLabel(title: macro.name, subtitle: ShowMacroCopy.stepCount(macro.steps.count))
                }
            }
            LabeledContent {
                Button("Add…") { editing = ShowMacro(name: "New Macro") }
                    .disabled(macros.isRunning)
                    .accessibilityLabel("Add a macro")
            } label: {
                SettingsRowLabel(title: "New Macro",
                                 subtitle: "Name it, then choose the commands it runs, in order.")
            }
        }
    }

    private var macrosFooter: String {
        let rules = "One macro runs at a time. A step whose output action conflicts with one still in progress waits for it to finish. An emergency stop cancels the running macro, and cancelling keeps the steps already completed."
        if macros.document.macros.isEmpty {
            return "A macro runs a list of studio commands in order, from here or from the command palette. \(rules)"
        }
        return "Run a macro from here or from the command palette. \(rules)"
    }

    private func remove(_ macro: ShowMacro) {
        var document = macros.document
        document.macros.removeAll { $0.id == macro.id }
        dispatcher.execute(.setShowMacros(document))
    }

    // MARK: - Run sheet

    /// The steps a macro will run, and whether each is available now, before
    /// it runs.
    private func runSheet(for macro: ShowMacro) -> some View {
        let actions = dispatcher.catalogueActions(includeMacros: false)
        let scenes = ShowMacroCopy.stagedScenes(in: actions)
        let unavailable = macros.availability(for: macro.id)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Run “\(macro.name)”")
                .studioTextStyle(.title2, weight: .bold)
            Text("Check the steps, then run the macro. A step that isn't available now may be by the time the macro reaches it.")
                .foregroundStyle(.studioSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                SettingsSection("Steps") {
                    if macro.steps.isEmpty {
                        SettingsEmptyRow("This macro has no steps yet.")
                    }
                    ForEach(Array(macro.steps.enumerated()), id: \.element.id) { index, step in
                        runStepRow(index: index, step: step,
                                   action: actions.first { $0.id == step.commandID },
                                   scenes: scenes)
                    }
                }
                if let unavailable {
                    Section { SettingsNotice(unavailable) }
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, -20)
            HStack {
                Button("Close") { preview = nil }
                Spacer()
                Button("Run Macro") { preview = nil; dispatcher.execute(.runMacro(macro.id)) }
                    .disabled(unavailable != nil)
            }
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 320)
    }

    private func runStepRow(index: Int, step: ShowMacroStep, action: StudioPaletteAction?,
                            scenes: [ShowMacroCopy.StagedScene]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(index + 1). \(action?.title ?? "Missing Command")")
            Text(ShowMacroCopy.summary(of: step, scenes: scenes))
                .studioTextStyle(.callout)
                .foregroundStyle(.studioSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let reason = action?.unavailableReason {
                Text("Not available now: \(reason)")
                    .studioTextStyle(.callout)
                    .foregroundStyle(.studioSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The words the Macros pages use for a step's delay, condition and failure
/// rule, so the run sheet and the editor say the same thing.
private enum ShowMacroCopy {
    /// A scene a step can wait on, with the name its command shows.
    struct StagedScene: Identifiable {
        let id: UUID
        let name: String
    }

    /// The scenes a "staged" condition can name, read from the scene
    /// commands the way the condition stores them.
    static func stagedScenes(in actions: [StudioPaletteAction]) -> [StagedScene] {
        actions.filter { $0.category == "Scenes" }.compactMap { action in
            guard let id = UUID(uuidString: String(action.id.dropFirst(6).dropLast(7))) else { return nil }
            let name = action.title.hasPrefix("Select ") ? String(action.title.dropFirst(7)) : action.title
            return StagedScene(id: id, name: name)
        }
    }

    static func title(of condition: ShowMacroCondition, scenes: [StagedScene]) -> String {
        switch condition {
        case .always:
            return "Always"
        case .commandAvailable:
            return "Command Is Available"
        case .streamLive:
            return "Stream Is Live"
        case .recordingActive:
            return "Recording Is Active"
        case .sceneStaged(let id):
            guard let scene = scenes.first(where: { $0.id == id }) else { return "A Removed Scene Is Staged" }
            return "“\(scene.name)” Is Staged"
        }
    }

    static func title(of policy: ShowMacroFailurePolicy) -> String {
        policy == .stop ? "Stop the Macro" : "Continue"
    }

    static func delay(_ seconds: Double) -> String {
        if seconds <= 0 { return "No delay" }
        if seconds == 1 { return "1 second" }
        return "\(seconds.formatted(.number)) seconds"
    }

    static func stepCount(_ count: Int) -> String {
        switch count {
        case 0: "No steps yet."
        case 1: "Runs 1 step."
        default: "Runs \(count) steps, in order."
        }
    }

    /// One line on when a step runs and what happens if it fails.
    static func summary(of step: ShowMacroStep, scenes: [StagedScene]) -> String {
        let parts = ["Delay: \(delay(step.delaySeconds))",
                     "Condition: \(title(of: step.condition, scenes: scenes))",
                     "If It Fails: \(title(of: step.failurePolicy))"]
        return parts.joined(separator: " · ")
    }
}

/// The macro editor sheet: the name, then one section per step with its
/// command, delay, condition and failure rule.
private struct ShowMacroEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ShowMacro
    let isNew: Bool
    let actions: [StudioPaletteAction]
    let onSave: (ShowMacro) -> Void

    init(initial: ShowMacro, isNew: Bool, actions: [StudioPaletteAction], onSave: @escaping (ShowMacro) -> Void) {
        _draft = State(initialValue: initial); self.isNew = isNew; self.actions = actions; self.onSave = onSave
    }

    private var choices: [StudioPaletteAction] { actions.filter { $0.command != nil && !$0.id.hasSuffix(".toggle") } }
    private var validationError: String? { ShowMacroDocument(macros: [draft]).validationError }

    var body: some View {
        let scenes = ShowMacroCopy.stagedScenes(in: actions)
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Macro" : "Edit Macro")
                .studioTextStyle(.title2, weight: .bold)
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                        .accessibilityLabel("Macro name")
                }
                if draft.steps.isEmpty {
                    SettingsSection("Steps") {
                        SettingsEmptyRow("No steps yet. Add the first one below.")
                    }
                }
                ForEach($draft.steps) { $step in
                    stepSection($step, scenes: scenes)
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, -20)
            if let validationError {
                SettingsNotice(validationError)
            }
            HStack {
                Button("Add Step") { if let first = choices.first { draft.steps.append(ShowMacroStep(commandID: first.id)) } }
                    .disabled(draft.steps.count >= 100)
                    .help("A macro can have up to 100 steps")
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { onSave(draft); dismiss() }
                    .disabled(validationError != nil)
            }
        }
        .padding(20)
        .frame(minWidth: 700, minHeight: 480)
    }

    private func stepSection(_ step: Binding<ShowMacroStep>, scenes: [ShowMacroCopy.StagedScene]) -> some View {
        let value = step.wrappedValue
        let index = draft.steps.firstIndex { $0.id == value.id } ?? 0
        let number = index + 1
        return SettingsSection("Step \(number)") {
            Picker("Command", selection: step.commandID) {
                if !choices.contains(where: { $0.id == value.commandID }) {
                    Text("Missing Command").tag(value.commandID)
                }
                ForEach(choices) { Text("\($0.category): \($0.title)").tag($0.id) }
            }
            .accessibilityLabel("Step \(number) command")
            TextField("Delay in Seconds", value: step.delaySeconds, format: .number)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel("Step \(number) delay in seconds")
            Picker("Condition", selection: step.condition) {
                Text(ShowMacroCopy.title(of: .always, scenes: scenes)).tag(ShowMacroCondition.always)
                Text(ShowMacroCopy.title(of: .commandAvailable, scenes: scenes)).tag(ShowMacroCondition.commandAvailable)
                Text(ShowMacroCopy.title(of: .streamLive, scenes: scenes)).tag(ShowMacroCondition.streamLive)
                Text(ShowMacroCopy.title(of: .recordingActive, scenes: scenes)).tag(ShowMacroCondition.recordingActive)
                ForEach(scenes) { scene in
                    Text("“\(scene.name)” Is Staged").tag(ShowMacroCondition.sceneStaged(scene.id))
                }
                if case .sceneStaged(let id) = value.condition, !scenes.contains(where: { $0.id == id }) {
                    Text(ShowMacroCopy.title(of: value.condition, scenes: scenes)).tag(value.condition)
                }
            }
            .accessibilityLabel("Step \(number) condition")
            Picker("If the Step Fails", selection: step.failurePolicy) {
                Text(ShowMacroCopy.title(of: ShowMacroFailurePolicy.stop)).tag(ShowMacroFailurePolicy.stop)
                Text(ShowMacroCopy.title(of: ShowMacroFailurePolicy.continue)).tag(ShowMacroFailurePolicy.continue)
            }
            .accessibilityLabel("If step \(number) fails")
            HStack {
                Spacer()
                Button("Move Up") { move(value.id, offset: -1) }
                    .disabled(index == 0)
                    .accessibilityLabel("Move step \(number) up")
                Button("Move Down") { move(value.id, offset: 1) }
                    .disabled(index >= draft.steps.count - 1)
                    .accessibilityLabel("Move step \(number) down")
                Button("Remove", role: .destructive) { draft.steps.removeAll { $0.id == value.id } }
                    .accessibilityLabel("Remove step \(number)")
            }
        }
    }

    private func move(_ id: UUID, offset: Int) {
        guard let index = draft.steps.firstIndex(where: { $0.id == id }) else { return }
        let next = min(draft.steps.count - 1, max(0, index + offset))
        guard next != index else { return }
        let step = draft.steps.remove(at: index); draft.steps.insert(step, at: next)
    }
}
