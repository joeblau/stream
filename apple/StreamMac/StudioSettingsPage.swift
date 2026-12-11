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
/// group's settings on the right, presented in a native modal window.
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
    @State private var settingsPath = NavigationPath()
    private struct Location: Equatable {
        let pane: StudioSettingsPane
        let path: NavigationPath
    }
    @State private var previous: [Location] = []
    @State private var next: [Location] = []

    private var location: Location { Location(pane: selection, path: settingsPath) }
    private var pathBinding: Binding<NavigationPath> {
        Binding(get: { settingsPath }, set: { visit(Location(pane: selection, path: $0)) })
    }

    private func visit(_ destination: Location) {
        guard location != destination else { return }
        previous.append(location)
        next.removeAll()
        restore(destination)
    }

    private func restore(_ destination: Location) {
        selection = destination.pane
        settingsPath = destination.path
    }

    private func goBack() {
        guard let destination = previous.popLast() else { return }
        next.append(location)
        restore(destination)
    }

    private func goForward() {
        guard let destination = next.popLast() else { return }
        previous.append(location)
        restore(destination)
    }

    private enum Subpage: String, Hashable {
        case camera = "Cameras", screen = "Screen Sharing", syphon = "Syphon", media = "Media"
        case slides = "PDF and Slides", audioSources = "Application Audio", ptz = "PTZ Controls"
        case virtualCamera = "Virtual Camera", display = "External Display", canvas = "Secondary Canvas"
        case guestConnection = "Guest Connection", guestLayouts = "Guest Layouts"
    }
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
    /// Keyboard focus in the group list. It starts on the selected group, not
    /// on the first row, so focus and selection never mark two rows at once.
    @FocusState private var focusedPane: StudioSettingsPane?

    var body: some View {
        HStack(spacing: 0) {
            groupList
                .frame(width: 220)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                header
                NavigationStack(path: pathBinding) {
                    detail.navigationDestination(for: Subpage.self) { page in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(page.rawValue).font(.headline).padding(.horizontal, 20).padding(.top, 12)
                            subpage(page)
                        }
                        .navigationBarBackButtonHidden()
                    }
                }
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
            visit(Location(pane: StudioSettingsPane(section), path: NavigationPath()))
            session.requestedSection = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: SettingsNavigationWindow.historyCommand)) { event in
            if event.object as? String == "[" { goBack() } else { goForward() }
        }
        .onExitCommand { goBackOrClose() }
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
        // A faint fill marks the sidebar column against the detail, the way a
        // system sidebar reads. No inset card and no second glass layer: glass
        // stacked on the sheet's glass is what made this look nested.
        .padding(.top, 46)
        .background(Color.primary.opacity(0.035))
        .defaultFocus($focusedPane, selection)
        .onAppear { focusedPane = selection }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings groups")
    }

    private func groupRow(_ pane: StudioSettingsPane) -> some View {
        let isSelected = pane == selection
        return Button {
            visit(Location(pane: pane, path: NavigationPath()))
            // A click doesn't move keyboard focus on macOS; without this the
            // focus ring stays on whichever row had it while another is
            // selected.
            focusedPane = pane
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
            // Keyboard focus draws the same rounded shape as the selection
            // instead of a square ring around the row.
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .focused($focusedPane, equals: pane)
        .accessibilityLabel("\(pane.title) settings")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                historyButton("Go Back", symbol: "chevron.backward", action: goBack)
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(previous.isEmpty)
                Divider().frame(height: 16)
                historyButton("Go Forward", symbol: "chevron.forward", action: goForward)
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(next.isEmpty)
            }
            .studioInteractiveGlass(in: Capsule())
            Text(selection.title)
                .studioTextStyle(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
    }

    private func historyButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 32, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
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
            subpageList([.guestConnection, .guestLayouts])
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
                     navigationPath: pathBinding,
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
            subpageList([.camera, .screen, .syphon, .media, .slides, .audioSources, .ptz])
        }
    }

    private var destinations: some View {
        DestinationManagerView(session: controller.destinations, programProfile: controller.activeProfile,
                               path: pathBinding)
    }

    private func goBackOrClose() {
        if !settingsPath.isEmpty { goBack() }
        else { onClose() }
    }

    /// Device and secondary outputs that sit beside the publishing
    /// destinations.
    private var outputs: some View {
        subpageList([.virtualCamera, .display, .canvas])
    }

    private func subpageList(_ pages: [Subpage]) -> some View {
        Form {
            Section {
                ForEach(pages, id: \.self) { page in
                    SettingsDrillInRow(page.rawValue) { pathBinding.wrappedValue.append(page) }
                }
            }
        }.formStyle(.grouped)
    }

    @ViewBuilder private func subpage(_ page: Subpage) -> some View {
        switch page {
        case .guestConnection: NativeInterviewView(manager: workspace.runtime.interviews)
        case .guestLayouts:
            GuestPreparationView(sceneStore: sceneStore, profile: controller.activeProfile,
                                 addToPreview: addGuestLayout, stagedScene: { previewProgram.stagedScene })
        default:
            Form {
                switch page {
                case .camera: CameraSourcesSectionView()
                case .screen: ScreenSourcesSectionView()
                case .syphon: SyphonSourcesSectionView()
                case .media: MediaSourcesSectionView()
                case .slides: PDFSourceSectionView()
                case .audioSources: AppAudioSourcesSectionView()
                case .ptz: PTZControlSectionView()
                case .virtualCamera: VirtualCameraOutputView(output: controller.virtualCameraOutput)
                case .display: ExternalDisplayOutputView(output: controller.externalDisplayOutput)
                case .canvas: SecondaryCanvasPanelView()
                case .guestConnection, .guestLayouts: EmptyView()
                }
            }.formStyle(.grouped)
        }
    }

    private var keyboard: some View {
        Form {
            Section {
                Button("Open Command Palette…") { shortcuts.palettePresented = true }
                    .help("Search and run any studio action (⇧⌘P)")
                Button("Edit Keyboard Shortcuts…") { shortcuts.editorPresented = true }
            } footer: {
                Group {
                    Text("The command palette and configurable shortcuts run the same commands as the studio. Global shortcuts require explicit consent in the shortcut editor.")
                }
                .settingsSectionFooter()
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

struct SettingsDrillInRow: View {
    let title: String
    let isConnected: Bool
    let action: () -> Void
    init(_ title: String, isConnected: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isConnected = isConnected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if isConnected {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text("Connected").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension View {
    /// The studio sets one explicit font for the whole interface (the
    /// Interface text size preference), which overrides a grouped form's own
    /// typography and leaves section headers and footers the same size as
    /// the rows. These restore the form's hierarchy at the chosen size:
    /// headers bold, footers one step smaller.
    func settingsSectionHeader() -> some View {
        studioTextStyle(.headline, weight: .bold)
    }

    func settingsSectionFooter() -> some View {
        studioTextStyle(.callout)
    }
}

/// Presents Settings as a modal with standard AppKit window controls.
struct StudioSettingsWindow<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        guard isPresented else {
            coordinator.window?.close()
            return
        }
        guard coordinator.window == nil else { return }
        let window = SettingsNavigationWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = view.window?.effectiveAppearance ?? NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: content())
        window.setContentSize(NSSize(width: 900, height: 600))
        window.center()
        coordinator.window = window
        coordinator.dismiss = { isPresented = false }
        window.delegate = coordinator
        DispatchQueue.main.async {
            guard coordinator.window === window else { return }
            window.makeKeyAndOrderFront(nil)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.dismiss = nil
        coordinator.window?.close()
    }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        var window: NSWindow?
        var dismiss: (() -> Void)?

        func windowWillClose(_ notification: Notification) {
            if NSApp.modalWindow === window { NSApp.stopModal() }
            window = nil
            dismiss?()
        }
    }
}


private final class SettingsNavigationWindow: NSWindow {
    static let historyCommand = Notification.Name("StudioSettingsHistoryCommand")

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if attachedSheet == nil, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers {
            switch key {
            case "[", "]":
                NotificationCenter.default.post(name: Self.historyCommand, object: key)
                return true
            case "w":
                performClose(nil)
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
