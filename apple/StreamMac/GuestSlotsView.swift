import SwiftUI

/// Guests › Guest Connection: the saved guest slots and the layout built from
/// them, as sections of the page that hosts them.
struct GuestSlotsView: View {
    @ObservedObject var store: SceneStore
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @State private var template: GuestSceneTemplate = .sideBySide

    var body: some View {
        SettingsSection("Saved Guest Slots",
                        footer: "Prepare up to 16 saved positions for guests. One guest can connect at a time; the other positions show their offline cards. A slot's display name is updated from the guest's own details, and a local name overrides it in this project.") {
            if store.guestSlots.isEmpty {
                SettingsEmptyRow("No saved guest slots yet.")
            }
            LabeledContent {
                Button("Add Slot") { _ = store.createGuestSlot(name: "Guest \(store.guestSlots.count + 1)") }
                    .disabled(store.guestSlots.count >= 16)
                    .accessibilityLabel("Add Saved Guest Slot")
            } label: {
                SettingsRowLabel(title: "Slots", subtitle: "\(store.guestSlots.count) of 16 used.")
            }
        }

        ForEach(store.guestSlots) { slot in
            SettingsSection(slot.name) {
                TextField("Slot Label", text: binding(slot.id, \.name))
                TextField("Display Name", text: binding(slot.id, \.displayName), prompt: Text("Updated by the Guest"))
                TextField("Local Name", text: .init(
                    get: { store.guestSlots.first(where: { $0.id == slot.id })?.localName ?? "" },
                    set: { value in update(slot.id) { $0.localName = value } }), prompt: Text("Optional"))
                TextField("Title", text: binding(slot.id, \.title))
                placeholder(slot.id, role: .camera)
                placeholder(slot.id, role: .screen)
                if slot.reconnectPeerID != nil {
                    LabeledContent {
                        Button("Forget") { update(slot.id) { $0.reconnectPeerID = nil } }
                            .accessibilityLabel("Forget Saved Reconnect Identity")
                    } label: {
                        SettingsRowLabel(title: "Saved Reconnect Identity",
                                         subtitle: "Returns the same guest to this slot when they reconnect. It doesn't admit them or allow them in Program.")
                    }
                }
            }
        }

        SettingsSection("Add a Layout",
                        footer: "A layout is added as ordinary layers you can edit. Names and titles follow their saved slot. Take publishes the layout; putting a guest On Air is a separate step.") {
            Picker("Layout", selection: $template) {
                ForEach(GuestSceneTemplate.allCases) { Text($0.rawValue).tag($0) }
            }
            .accessibilityLabel("Editable Layout")
            HStack {
                Spacer()
                Button("Add Guest Layout to Preview") {
                    if let scene = template.scene(slots: store.guestSlots, sources: store.sources,
                        hostCamera: store.sources.first(where: { $0.payload.isCamera })?.id) {
                        dispatcher.execute(.insertScene(scene))
                    }
                }.disabled(store.guestSlots.isEmpty)
            }
        }
    }

    private func binding(_ id: UUID, _ path: WritableKeyPath<GuestSlot, String>) -> Binding<String> {
        .init(get: { store.guestSlots.first(where: { $0.id == id })?[keyPath: path] ?? "" },
              set: { value in update(id) { $0[keyPath: path] = value } })
    }
    private func update(_ id: UUID, _ body: (inout GuestSlot) -> Void) {
        guard var slot = store.guestSlots.first(where: { $0.id == id }) else { return }
        body(&slot); store.replaceGuestSlot(slot)
    }

    /// The card a layout shows in a slot's camera or screen position while
    /// its guest is away: the switch, then the card's message and color.
    @ViewBuilder
    private func placeholder(_ id: UUID, role: GuestSourceRole) -> some View {
        let path: WritableKeyPath<GuestSlot, GuestOfflinePlaceholder> = role == .camera ? \.cameraPlaceholder : \.screenPlaceholder
        let source = role == .camera ? "Camera" : "Screen"
        Toggle("\(source) Offline Card", isOn: .init(
            get: { store.guestSlots.first(where: { $0.id == id })?[keyPath: path].visible ?? false },
            set: { enabled in update(id) { $0[keyPath: path].visible = enabled } }))
        TextField("Offline Message", text: .init(
            get: { store.guestSlots.first(where: { $0.id == id })?[keyPath: path].message ?? "" },
            set: { value in update(id) { $0[keyPath: path].message = value } }))
            .accessibilityLabel("\(source) offline message")
            .padding(.leading, 16)
        ColorPicker("Card Color", selection: .init(
            get: {
                let rgb = HexColor.components(store.guestSlots.first(where: { $0.id == id })?[keyPath: path].colorHex ?? "#253858")
                return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
            },
            set: { value in
                let rgb = NSColor(value).usingColorSpace(.sRGB) ?? NSColor(value)
                update(id) { $0[keyPath: path].colorHex = HexColor.string(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent)) }
            }), supportsOpacity: false)
            .accessibilityLabel("\(source) card color")
            .padding(.leading, 16)
    }
}
