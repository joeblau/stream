import SwiftUI
import StreamCore

/// Guests › Guest Layouts. Prepares saved sources and editable layouts. Live
/// interview controls must use the separate current-connection controls and
/// qualified native transport.
///
/// A check compiles this file on its own with the settings components and a
/// handful of model files, so it uses nothing else from the app.
struct GuestPreparationView: View {
    @ObservedObject var sceneStore: SceneStore
    let profile: OutputProfile
    let addToPreview: (Scene) -> Void
    var stagedScene: () -> Scene? = { nil }
    @State private var template: GuestLayoutTemplate = .sideBySide
    @State private var error: String?

    var body: some View {
        SettingsForm {
            SettingsSection("Guest Slots",
                            footer: "A slot holds a guest's camera, separate screen source, name and title, so you can build layouts before the guest arrives. Slots are saved with this project. They don't start a connection or add to how many guests can connect. Invitations, admission, return feeds and private controls are in Guest Connection.") {
                if sceneStore.guestSlots.isEmpty {
                    SettingsEmptyRow("No guest slots yet.")
                }
                LabeledContent {
                    Button("Add Slot") { _ = sceneStore.addGuestSlot() }
                        .disabled(sceneStore.guestSlots.count >= 16)
                } label: {
                    SettingsRowLabel(title: "Slots", subtitle: "\(sceneStore.guestSlots.count) of 16 used.")
                }
                if let error {
                    SettingsNotice(error, kind: .error)
                }
            }

            ForEach(sceneStore.guestSlots) { slot in
                GuestSlotEditor(slot: slot, save: sceneStore.updateGuestSlot) {
                    if stagedScene().map({ slot.isReferenced(by: $0) }) == true || !sceneStore.removeGuestSlot(slot.id) {
                        error = "This slot is used by a scene or overlay. Remove its camera, screen and captions from those layers first."
                    }
                }
            }

            SettingsSection("Add a Layout",
                            footer: "A layout is added as ordinary layers you can edit, with separate framing for each camera and screen. Names and titles follow each slot's saved details. Placeholder messages and colors apply to layouts you add from now on; edit existing placeholders in Layers.") {
                Picker(selection: $template) {
                    ForEach(GuestLayoutTemplate.allCases) { item in Text(item.rawValue).tag(item) }
                } label: {
                    SettingsRowLabel(title: "Layout", subtitle: template.guidance)
                }
                if sceneStore.guestSlots.count < template.minimumSlots {
                    SettingsNotice(template.minimumSlots == 1
                                   ? "This layout needs a guest slot."
                                   : "This layout needs \(template.minimumSlots) guest slots.",
                                   kind: .info)
                }
                HStack {
                    Spacer()
                    Button("Add Layout to Preview") {
                        if let scene = template.scene(slots: sceneStore.guestSlots, profile: profile) {
                            addToPreview(scene)
                        }
                    }.disabled(sceneStore.guestSlots.count < template.minimumSlots)
                }
            }
        }
    }
}

/// One slot's details, as a section of the page. Edits wait in a draft until
/// they are saved.
private struct GuestSlotEditor: View {
    let slot: GuestSlot
    let save: (GuestSlot) -> Void
    let remove: () -> Void
    @State private var draft: GuestSlot

    /// The colors the picker offers. A slot can hold another one, chosen in
    /// Guest Connection.
    private static let placeholderColors = ["#253858", "#25282D", "#443358", "#25483D"]

    init(slot: GuestSlot, save: @escaping (GuestSlot) -> Void, remove: @escaping () -> Void) {
        self.slot = slot; self.save = save; self.remove = remove
        _draft = State(initialValue: slot)
    }

    var body: some View {
        SettingsSection(slot.name) {
            TextField("Name", text: $draft.name)
                .onChange(of: slot) { _, updated in draft = updated }
            TextField("Title", text: $draft.title)
            TextField("Offline Message", text: $draft.offlineMessage)
            Picker("Placeholder Color", selection: $draft.placeholderColorHex) {
                Text("Blue").tag("#253858")
                Text("Charcoal").tag("#25282D")
                Text("Purple").tag("#443358")
                Text("Green").tag("#25483D")
                if !Self.placeholderColors.contains(draft.placeholderColorHex) {
                    Text("Custom").tag(draft.placeholderColorHex)
                }
            }
            HStack {
                Button("Remove", role: .destructive, action: remove)
                    .accessibilityLabel("Remove \(slot.name)")
                Spacer()
                Button("Save") { save(draft) }.disabled(draft == slot)
                    .accessibilityLabel("Save \(slot.name)")
            }
        }
    }
}
