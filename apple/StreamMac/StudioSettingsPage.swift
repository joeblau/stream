import SwiftUI
import StreamCore

/// Every group in the studio settings page. The studio window itself holds
/// only scenes, the monitors with the layer editor, and comments; everything
/// else a production needs to configure lives in exactly one of these groups.
enum StudioSettingsPane: String, CaseIterable, Identifiable, Hashable {
    case general
    case sources, capturePrivacy, assets, transitions
    case destinations, video, outputs
    case audio, mixer, sound
    case comments, guests
    case macros, shortcuts, controllers
    case diagnostics, help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .sources: "Sources"
        case .capturePrivacy: "Capture Privacy"
        case .assets: "Assets"
        case .transitions: "Transitions"
        case .destinations: "Destinations"
        case .video: "Video"
        case .outputs: "Outputs"
        case .audio: "Audio"
        case .mixer: "Mixer"
        case .sound: "Sound"
        case .comments: "Comments"
        case .guests: "Guests"
        case .macros: "Macros"
        case .shortcuts: "Keyboard"
        case .controllers: "Controllers"
        case .diagnostics: "Diagnostics"
        case .help: "Help"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape.fill"
        case .sources: "video.fill"
        case .capturePrivacy: "hand.raised.fill"
        case .assets: "photo.on.rectangle.angled"
        case .transitions: "rectangle.2.swap"
        case .destinations: "dot.radiowaves.left.and.right"
        case .video: "film"
        case .outputs: "rectangle.on.rectangle"
        case .audio: "waveform"
        case .mixer: "slider.vertical.3"
        case .sound: "speaker.wave.2.fill"
        case .comments: "bubble.left.and.bubble.right.fill"
        case .guests: "person.2.fill"
        case .macros: "play.square.stack.fill"
        case .shortcuts: "keyboard.fill"
        case .controllers: "dial.medium.fill"
        case .diagnostics: "waveform.path.ecg"
        case .help: "questionmark.circle.fill"
        }
    }

    /// The icon tile color, in the manner of the system settings list.
    var tint: Color {
        switch self {
        case .general, .shortcuts, .controllers: .gray
        case .sources, .assets, .transitions: .blue
        case .capturePrivacy: .indigo
        case .destinations, .video, .outputs: .red
        case .audio, .mixer, .sound: .orange
        case .comments, .guests: .green
        case .macros: .purple
        case .diagnostics: .teal
        case .help: .blue
        }
    }

    /// Wide working surfaces use the whole detail column; forms keep a
    /// readable measure.
    var usesFullWidth: Bool {
        switch self {
        case .mixer, .sound, .assets, .sources, .outputs, .guests: true
        default: false
        }
    }

    /// The group list, in display order.
    static let sections: [(title: String, panes: [StudioSettingsPane])] = [
        ("Studio", [.general, .sources, .capturePrivacy, .assets, .transitions]),
        ("Output", [.destinations, .video, .outputs]),
        ("Audio", [.audio, .mixer, .sound]),
        ("Audience", [.comments, .guests]),
        ("Control", [.macros, .shortcuts, .controllers]),
        ("Support", [.diagnostics, .help]),
    ]

    /// The group a W04/W06 deep link (`.openSettings(section)`) lands on.
    init(_ section: SettingsSession.Section) {
        switch section {
        case .connection: self = .destinations
        case .video: self = .video
        case .audio: self = .audio
        case .chat: self = .comments
        case .application: self = .general
        case .capturePrivacy: self = .capturePrivacy
        }
    }
}

/// The studio settings page: the list of groups on the left, the selected
/// group's settings on the right. It covers the studio panels inside the one
/// studio window (W01 — no second window) and closes with Done or Escape.
///
/// Draft-backed groups (video, audio, capture privacy) keep the W04 contract:
/// edits reach the store and pipeline only through Apply. The live working
/// surfaces (mixer, sound, sources, destinations, guests, macros, assets)
/// act through the W05 dispatcher exactly as they did in the studio window.
struct StudioSettingsPage: View {
    @Binding var selection: StudioSettingsPane
    @ObservedObject var session: SettingsSession
    @ObservedObject var shortcuts: StudioShortcutController
    let chat: RestreamChat
    /// Destinations: whether the preflight disclosure is expanded.
    @Binding var showPreflight: Bool
    /// Diagnostics: whether the studio window shows its live stats strip.
    @Binding var showStatusStrip: Bool
    var onClose: () -> Void
    var onResetLayout: () -> Void
    /// Guests: stages a prepared layout; returns nothing, reports rejection
    /// through the caller.
    var addGuestLayout: (Scene) -> Void

    @EnvironmentObject private var workspace: StudioWorkspace
    @EnvironmentObject private var sceneStore: SceneStore
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var previewProgram: PreviewProgramModel
    @EnvironmentObject private var localControl: StudioLocalControlServer

    var body: some View {
        HStack(spacing: 0) {
            groupList
                .frame(width: 220)
            Divider()
            VStack(spacing: 0) {
                header
                Divider()
                detail
                    .scrollContentBackground(.hidden)
                    .frame(maxWidth: selection.usesFullWidth ? .infinity : 720,
                           maxHeight: .infinity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: session.requestedSection, initial: true) { _, section in
            // W06 deep link (e.g. the first-run flow's destination step):
            // show the requested group, then consume the request.
            guard let section else { return }
            selection = StudioSettingsPane(section)
            session.requestedSection = nil
        }
        .onExitCommand { onClose() }
    }

    // MARK: - Group list

    private var groupList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(StudioSettingsPane.sections, id: \.title) { section in
                    Text(section.title)
                        .studioTextStyle(.caption, weight: .semibold)
                        .foregroundStyle(.studioSecondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 12)
                        .padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(section.panes) { pane in
                        groupRow(pane)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 12)
        }
        .studioGlassNavigation()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings groups")
    }

    private func groupRow(_ pane: StudioSettingsPane) -> some View {
        let isSelected = pane == selection
        return Button {
            selection = pane
        } label: {
            HStack(spacing: 8) {
                Image(systemName: pane.systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(pane.tint.gradient, in: RoundedRectangle(cornerRadius: 5))
                Text(pane.title).studioTextStyle(.body)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.primary.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(pane.title) settings")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var header: some View {
        HStack {
            Text(selection.title)
                .studioTextStyle(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Done", action: onClose)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close settings")
                .help("Return to the studio — unapplied edits stay in the draft")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Groups

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .general: form(.general)
        case .video: form(.video)
        case .capturePrivacy: form(.capturePrivacy)
        case .audio: form(.audio)
        case .comments: form(.chat)
        case .controllers: form(.controllers)
        case .sources: sources
        case .assets:
            // P03 (issue #80): inventory, availability badges, and
            // missing-asset repair.
            AssetLibraryPanelView()
        case .transitions:
            Form { TransitionSettingsSectionView(scope: .projectDefault) }
                .formStyle(.grouped)
        case .destinations: destinations
        case .outputs: outputs
        case .mixer:
            // A04 (issue #83): one strip per active audio channel plus the
            // program/monitor masters.
            MixerPanelView()
        case .sound:
            // A03 (issue #98): soundboard pads, music playlists, and the
            // staged scene's sounds.
            SoundboardPanelView()
                .environmentObject(dispatcher.soundboardStore)
                .environmentObject(dispatcher.soundboard)
        case .guests:
            TabView {
                NativeInterviewView(manager: workspace.runtime.interviews)
                    .tabItem { Text("Connection") }
                GuestPreparationView(sceneStore: sceneStore,
                                     profile: controller.activeProfile,
                                     addToPreview: addGuestLayout,
                                     stagedScene: { previewProgram.stagedScene })
                    .tabItem { Text("Layouts") }
            }
            .padding(.top, 8)
        case .macros: ShowMacroPanelView(macros: dispatcher.macros)
        case .shortcuts: keyboard
        case .diagnostics: diagnostics
        case .help: StudioHelpView()
        }
    }

    private func form(_ group: SettingsView.SettingsGroup) -> some View {
        SettingsView(session: session,
                     chat: chat,
                     group: group,
                     onResetLayout: onResetLayout,
                     localControl: localControl,
                     adapters: workspace.runtime.adapters,
                     controllers: workspace.runtime.controllers)
            // Each group owns its own form state (scroll position, pickers).
            .id(group)
    }

    /// Every capture and playback source the project can bind a layer to.
    private var sources: some View {
        VStack(spacing: 0) {
            // C01 (issue #76): live tiles for every camera source; clicking
            // assigns a camera to the selected camera layer (or adds one).
            CameraSwitcherView()
            Divider()
            Form {
                // C01: the camera-source registry.
                CameraSourcesSectionView()
                // C02 (issue #77): pinned display/window/application sources.
                ScreenSourcesSectionView()
                // C09 (issue #163): Syphon server sources.
                SyphonSourcesSectionView()
                // A02 (issue #97): media file sources.
                MediaSourcesSectionView()
                // G06 (issue #113): PDF/slide-deck sources.
                PDFSourceSectionView()
                // A06 (issue #118): app/system audio-only sources.
                AppAudioSourcesSectionView()
                // E06 (issue #165): VISCA-over-IP PTZ targets, presets, and
                // opt-in recall-on-Take links.
                PTZControlSectionView()
            }
            .formStyle(.grouped)
        }
    }

    private var destinations: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                DestinationManagerView(session: controller.destinations,
                                       programProfile: controller.activeProfile)
                DisclosureGroup("Preflight and Local Rehearsal", isExpanded: $showPreflight) {
                    StreamPreflightView()
                }
                .padding(10)
            }
        }
    }

    /// Device and secondary outputs that sit beside the publishing
    /// destinations.
    private var outputs: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                outputGroup("Virtual Camera") {
                    VirtualCameraOutputView(output: controller.virtualCameraOutput)
                }
                outputGroup("External Display") {
                    ExternalDisplayOutputView(output: controller.externalDisplayOutput)
                }
                outputGroup("Secondary Canvas") {
                    SecondaryCanvasPanelView()
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func outputGroup(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).studioTextStyle(.headline)
            content()
        }
    }

    private var keyboard: some View {
        Form {
            Section {
                Button("Open Command Palette…") { shortcuts.palettePresented = true }
                    .help("Search and run any studio action (⇧⌘P)")
                Button("Edit Keyboard Shortcuts…") { shortcuts.editorPresented = true }
            } footer: {
                Text("The command palette and configurable shortcuts run the same commands as the studio. Global shortcuts require explicit consent in the shortcut editor.")
            }
        }
        .formStyle(.grouped)
    }

    private var diagnostics: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Toggle("Show live stream stats in the studio window", isOn: $showStatusStrip)
                StatsHUDView(stream: controller)
                Divider()
                StudioDiagnosticsView()
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
