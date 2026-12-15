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

    /// One sentence on what the group is for, shown under its name.
    var summary: String {
        switch self {
        case .general: "Permissions, text size and the layout of the studio window."
        case .sources: "The cameras, screens, media and audio your scenes can show."
        case .capturePrivacy: "What screen captures include, and the apps they always leave out."
        case .assets: "The image, video and sound files this project uses."
        case .transitions: "How Program moves from one scene to the next."
        case .destinations: "Where your stream goes when you go live."
        case .video: "The canvas size, frame rate and encoding of your program."
        case .outputs: "Send Program to other apps, a second display or a second layout."
        case .audio: "Your microphone, extra inputs and what you hear in your headphones."
        case .mixer: "Levels, mutes and routing for every audio channel."
        case .sound: "Soundboard pads, music playlists and scene sounds."
        case .comments: "Chat accounts, and how a pinned comment looks on Program."
        case .guests: "Invite a remote guest and prepare the layouts they appear in."
        case .macros: "Sequences of studio actions that run from one command."
        case .shortcuts: "The command palette and your keyboard shortcuts."
        case .controllers: "Stream Deck, MIDI, OSC and other ways to run the studio."
        case .diagnostics: "Live performance numbers and a report you can export."
        case .help: "How the studio works, one topic at a time."
        }
    }

    /// Words that find this group from the sidebar's search field besides its
    /// own name. Lowercase.
    var keywords: [String] {
        switch self {
        case .general: ["permissions", "camera access", "microphone access", "screen recording", "text size",
                        "contrast", "motion", "appearance", "accessibility", "layout", "interface"]
        case .sources: ["camera", "screen sharing", "window", "syphon", "media", "video file", "pdf", "slides",
                        "application audio", "ptz", "input"]
        case .capturePrivacy: ["cursor", "exclude", "hidden apps", "privacy", "app audio"]
        case .assets: ["library", "images", "files", "logo", "missing"]
        case .transitions: ["dissolve", "cut", "stinger", "wipe", "duration", "fade"]
        case .destinations: ["youtube", "twitch", "kick", "restream", "rtmp", "srt", "whip", "stream key",
                             "go live", "accounts", "events", "preflight", "rehearsal"]
        case .video: ["canvas", "resolution", "1080p", "720p", "frame rate", "fps", "bitrate", "codec",
                      "h.264", "hevc"]
        case .outputs: ["virtual camera", "external display", "secondary canvas", "vertical", "clean feed"]
        case .audio: ["microphone", "input", "volume", "voice polish", "monitoring", "headphones", "echo",
                      "feedback", "delay", "sync", "ducking"]
        case .mixer: ["levels", "fader", "mute", "solo", "gain", "effects", "bus"]
        case .sound: ["soundboard", "pads", "music", "playlist", "stinger", "scene sounds"]
        case .comments: ["chat", "youtube", "twitch", "restream", "pinned comment", "avatar", "presentation"]
        case .guests: ["interview", "invite", "remote", "layout", "talkback"]
        case .macros: ["automation", "sequence", "steps", "show"]
        case .shortcuts: ["keyboard", "shortcuts", "command palette", "hotkeys", "global"]
        case .controllers: ["stream deck", "midi", "osc", "pairing", "local control", "adapters", "hardware"]
        case .diagnostics: ["stats", "performance", "fps", "health", "export", "dropped frames"]
        case .help: ["guide", "how to", "topics"]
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
        case .assets: self = .assets
        case .sources: self = .sources
        }
    }
}

extension SettingsPaneHeader {
    /// The header that opens `pane`'s first page.
    init(_ pane: StudioSettingsPane) {
        self.init(systemImage: pane.systemImage, tint: pane.tint, title: pane.title, summary: pane.summary)
    }
}

/// The pages the shell itself pushes onto a group. Groups with richer
/// navigation (destinations, comments, audio, controllers) declare their own.
fileprivate enum SettingsSubpage: String, Hashable, CaseIterable {
    case camera = "Cameras", screen = "Screen Sharing", syphon = "Syphon", media = "Media"
    case slides = "PDF and Slides", audioSources = "Application Audio", ptz = "PTZ Controls"
    case virtualCamera = "Virtual Camera", display = "External Display", canvas = "Secondary Canvas"
    case guestConnection = "Guest Connection", guestLayouts = "Guest Layouts"

    var title: String { rawValue }

    /// The group this page belongs to.
    var pane: StudioSettingsPane {
        switch self {
        case .camera, .screen, .syphon, .media, .slides, .audioSources, .ptz: .sources
        case .virtualCamera, .display, .canvas: .outputs
        case .guestConnection, .guestLayouts: .guests
        }
    }

    var systemImage: String {
        switch self {
        case .camera: "camera.fill"
        case .screen: "macwindow.on.rectangle"
        case .syphon: "square.stack.3d.up.fill"
        case .media: "play.rectangle.fill"
        case .slides: "doc.richtext.fill"
        case .audioSources: "speaker.wave.2.fill"
        case .ptz: "arrow.up.and.down.and.arrow.left.and.right"
        case .virtualCamera: "web.camera.fill"
        case .display: "display"
        case .canvas: "rectangle.split.2x1.fill"
        case .guestConnection: "person.crop.circle.badge.plus"
        case .guestLayouts: "rectangle.3.group.fill"
        }
    }

    var tint: Color {
        switch self {
        case .camera, .display: .blue
        case .screen, .canvas: .indigo
        case .syphon, .guestLayouts: .teal
        case .media: .pink
        case .slides: .orange
        case .audioSources: .purple
        case .ptz: .gray
        case .virtualCamera, .guestConnection: .green
        }
    }

    /// The second line of the page's row, where the name alone isn't enough.
    var subtitle: String? {
        switch self {
        case .virtualCamera: "Appear as a camera in video calls and other apps."
        case .display: "Show Program full screen on another display."
        case .canvas: "A second layout of Program, such as vertical video."
        case .guestConnection: "Connect your interview service and invite a guest."
        case .guestLayouts: "Prepare the layouts a guest's camera and screen appear in."
        default: nil
        }
    }
}

/// The studio settings page, in its own window: the groups in a sidebar, the
/// selected group beside it, and pages that push onto that group. The toolbar
/// names the page being shown and steps back and forward through the pages
/// visited.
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
    /// Diagnostics: whether the studio window shows its live stream stats.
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

    private typealias Subpage = SettingsSubpage

    // MARK: - Where you are, and where you have been

    @State private var settingsPath = NavigationPath()
    /// The group `settingsPath` belongs to; nil until the first visit.
    @State private var pathPane: StudioSettingsPane?
    /// A page waiting to be pushed in a group that is only now being selected.
    @State private var pendingPath: NavigationPath?
    private struct Location: Equatable {
        let pane: StudioSettingsPane
        let path: NavigationPath
    }
    @State private var previous: [Location] = []
    @State private var next: [Location] = []

    private var location: Location { Location(pane: selection, path: pendingPath ?? settingsPath) }
    private var pathBinding: Binding<NavigationPath> {
        Binding(get: { settingsPath }, set: { path in
            // The split view empties this stack itself whenever the sidebar
            // selection changes. That is part of arriving at a group, not a
            // visit of its own, so it must not enter the history.
            noteSelectionChangedOutside()
            if pendingPath != nil, path.isEmpty { return }
            visit(Location(pane: selection, path: path))
        })
    }

    private func visit(_ destination: Location) {
        guard location != destination else { return }
        previous.append(location)
        next.removeAll()
        restore(destination)
    }

    private func restore(_ destination: Location) {
        shownResult = nil
        let changesGroup = destination.pane != selection
        pathPane = destination.pane
        selection = destination.pane
        guard changesGroup, !destination.path.isEmpty else {
            pendingPath = nil
            settingsPath = destination.path
            return
        }
        // A page in another group: select the group first, and push the page
        // once the split view has finished emptying the stack for it.
        settingsPath = NavigationPath()
        pendingPath = destination.path
        Task { @MainActor in
            guard let path = pendingPath else { return }
            pendingPath = nil
            settingsPath = path
        }
    }

    /// The group was changed from outside this page (a menu command, a link
    /// from the studio window): leave the page that was showing, and keep it
    /// in the history so Back returns to it.
    private func noteSelectionChangedOutside() {
        guard let shown = pathPane, shown != selection else { return }
        previous.append(Location(pane: shown, path: pendingPath ?? settingsPath))
        next.removeAll()
        shownResult = nil
        pathPane = selection
        pendingPath = nil
        settingsPath = NavigationPath()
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

    private func goBackOrClose() {
        if !settingsPath.isEmpty { goBack() } else { onClose() }
    }

    // MARK: - Sidebar selection and search

    /// A row of the sidebar: a group, or (in search results) one of its pages.
    private enum SidebarItem: Hashable {
        case pane(StudioSettingsPane)
        case page(SettingsSubpage)
    }

    @State private var query = ""
    /// The search result the detail is showing, so its row stays selected.
    @State private var shownResult: SidebarItem?

    private var sidebarSelection: Binding<SidebarItem?> {
        Binding(get: { shownResult ?? .pane(selection) }, set: { item in
            switch item {
            case .pane(let pane):
                visit(Location(pane: pane, path: NavigationPath()))
            case .page(let page):
                var path = NavigationPath()
                path.append(page)
                visit(Location(pane: page.pane, path: path))
                shownResult = item
            case nil:
                break
            }
        })
    }

    /// The rows matching the search field, or nil while it is empty: groups
    /// whose name matches, then groups found by a keyword, then pages.
    private var searchResults: [SidebarItem]? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let ordered = StudioSettingsPane.sections.flatMap(\.panes)
        let byName = ordered.filter { $0.title.lowercased().contains(needle) }
        let byKeyword = ordered.filter { pane in
            !byName.contains(pane) && pane.keywords.contains { $0.contains(needle) }
        }
        let pages = Subpage.allCases.filter { $0.title.lowercased().contains(needle) }
        return (byName + byKeyword).map(SidebarItem.pane) + pages.map(SidebarItem.page)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
        } detail: {
            NavigationStack(path: pathBinding) {
                root
                    .settingsBottomBar()
                    .navigationTitle(selection.title)
                    .navigationDestination(for: Subpage.self) { page in
                        subpage(page).settingsPage(page.title)
                    }
                    .navigationDestination(for: StudioDiagnosticsPage.self) { page in
                        StudioDiagnosticsPageView(page: page).settingsPage(page.title)
                    }
            }
        }
        // Edits to the draft-backed groups wait in a bar at the foot of
        // whichever page is showing until they are applied or reverted.
        // Each page places the bar itself (a pushed page covers anything
        // laid out around the stack), and the value is set out here because
        // a pushed page doesn't see one set on the stack.
        .environment(\.settingsPageBottomBar,
                     session.isDirty ? AnyView(SettingsApplyBar(session: session)) : nil)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                ControlGroup {
                    Button(action: goBack) { Label("Back", systemImage: "chevron.backward") }
                        .disabled(previous.isEmpty)
                        .help("Back (⌘[)")
                    Button(action: goForward) { Label("Forward", systemImage: "chevron.forward") }
                        .disabled(next.isEmpty)
                        .help("Forward (⌘])")
                }
                .controlGroupStyle(.navigation)
            }
        }
        .onChange(of: selection, initial: true) { _, new in
            if pathPane == nil { pathPane = new } else { noteSelectionChangedOutside() }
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

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            if let searchResults {
                if searchResults.isEmpty {
                    Text("No Results")
                        .foregroundStyle(.studioSecondary)
                        .selectionDisabled()
                }
                ForEach(searchResults, id: \.self) { item in
                    resultRow(item).tag(item)
                }
            } else {
                ForEach(StudioSettingsPane.sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.panes) { pane in
                            paneRow(pane).tag(SidebarItem.pane(pane))
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $query, placement: .sidebar, prompt: "Search")
        // A window the app hosts itself ignores the column width alone and
        // gives the sidebar its 144-point minimum; the frame holds it.
        .frame(minWidth: StudioSettingsMetrics.sidebarWidth)
        .navigationSplitViewColumnWidth(StudioSettingsMetrics.sidebarWidth)
        .toolbar(removing: .sidebarToggle)
        .accessibilityLabel("Settings groups")
    }

    private func paneRow(_ pane: StudioSettingsPane) -> some View {
        Label {
            Text(pane.title).studioTextStyle(.body, weight: pane == selection ? .semibold : .regular)
        } icon: {
            SettingsIconTile(systemImage: pane.systemImage, tint: pane.tint)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // The list only reports a change of selection. Clicking the group
        // that is already selected, from one of its pages, returns to its
        // first page.
        .gesture(TapGesture().onEnded { visit(Location(pane: pane, path: NavigationPath())) },
                 isEnabled: pane == selection && !settingsPath.isEmpty)
        .accessibilityLabel("\(pane.title) settings")
    }

    @ViewBuilder
    private func resultRow(_ item: SidebarItem) -> some View {
        switch item {
        case .pane(let pane):
            paneRow(pane)
        case .page(let page):
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(page.title)
                    Text(page.pane.title)
                        .studioTextStyle(.caption)
                        .foregroundStyle(.studioSecondary)
                }
            } icon: {
                SettingsIconTile(systemImage: page.systemImage, tint: page.tint)
            }
            .accessibilityLabel("\(page.title), in \(page.pane.title) settings")
        }
    }

    // MARK: - Groups

    /// The first page of the selected group.
    @ViewBuilder
    private var root: some View {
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
            workingSurface { AssetLibraryPanelView() }
        case .transitions:
            SettingsForm {
                SettingsPaneHeader(.transitions)
                TransitionSettingsSectionView(scope: .projectDefault)
            }
        case .destinations:
            DestinationManagerView(session: controller.destinations, programProfile: controller.activeProfile,
                                   path: pathBinding)
        case .outputs: outputs
        case .mixer:
            // A04 (issue #83): one strip per active audio channel plus the
            // program/monitor masters.
            workingSurface { MixerPanelView() }
        case .sound:
            // A03 (issue #98): soundboard pads, music playlists, and the
            // staged scene's sounds.
            workingSurface {
                SoundboardPanelView()
                    .environmentObject(dispatcher.soundboardStore)
                    .environmentObject(dispatcher.soundboard)
            }
        case .guests: guests
        case .macros: workingSurface { ShowMacroPanelView(macros: dispatcher.macros) }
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

    /// A mixer, a pad grid or a file library: a tool that fills the detail
    /// column instead of a form.
    private func workingSurface<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func pageLink(_ page: Subpage, detail: String? = nil) -> some View {
        SettingsLink(page.title, subtitle: page.subtitle, systemImage: page.systemImage, tint: page.tint,
                     detail: detail, value: page)
    }

    /// How many registered sources of one kind the project has, as a row's
    /// value; nothing when there are none.
    private func sourceCount(_ matches: (LayerPayload) -> Bool) -> String? {
        let count = sceneStore.sources.filter { matches($0.payload) }.count
        return count == 0 ? nil : String(count)
    }

    /// Every capture and playback source the project can bind a layer to.
    private var sources: some View {
        SettingsForm {
            SettingsPaneHeader(.sources)
            // C01 (issue #76): live tiles for every camera source; clicking
            // assigns a camera to the selected camera layer (or adds one).
            SettingsSection("Connected Cameras", systemImage: "video",
                            footer: "Click a camera to add it to the scene. With a camera layer selected, the click swaps that layer's camera and keeps its framing.") {
                CameraSwitcherView()
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            }
            SettingsSection("Video", systemImage: "film") {
                pageLink(.camera, detail: sourceCount(\.isCamera))
                pageLink(.screen, detail: sourceCount(\.isScreen))
                pageLink(.syphon, detail: sourceCount(\.isSyphon))
                pageLink(.media, detail: sourceCount(\.isMedia))
                pageLink(.slides, detail: sourceCount(\.isPDF))
            }
            SettingsSection("Audio", systemImage: "waveform") {
                pageLink(.audioSources, detail: sourceCount(\.isAppAudio))
            }
            SettingsSection("Camera Control", systemImage: "viewfinder") {
                pageLink(.ptz)
            }
        }
    }

    /// Device and secondary outputs that sit beside the publishing
    /// destinations.
    private var outputs: some View {
        SettingsForm {
            SettingsPaneHeader(.outputs)
            Section {
                VirtualCameraLink(output: controller.virtualCameraOutput)
                ExternalDisplayLink(output: controller.externalDisplayOutput)
                pageLink(.canvas)
            }
        }
    }

    private var guests: some View {
        SettingsForm {
            SettingsPaneHeader(.guests)
            Section {
                pageLink(.guestConnection)
                pageLink(.guestLayouts)
            }
        }
    }

    @ViewBuilder private func subpage(_ page: Subpage) -> some View {
        switch page {
        case .guestConnection: NativeInterviewView(manager: workspace.runtime.interviews)
        case .guestLayouts:
            GuestPreparationView(sceneStore: sceneStore, profile: controller.activeProfile,
                                 addToPreview: addGuestLayout, stagedScene: { previewProgram.stagedScene })
        default:
            SettingsForm {
                switch page {
                case .camera: CameraSourcesSectionView()
                case .screen: ScreenSourcesSectionView()
                case .syphon: SyphonSourcesSectionView()
                case .media: MediaSourcesSectionView(layout: .settings)
                case .slides: PDFSourceSectionView()
                case .audioSources: AppAudioSourcesSectionView()
                case .ptz: PTZControlSectionView()
                case .virtualCamera: VirtualCameraOutputView(output: controller.virtualCameraOutput)
                case .display: ExternalDisplayOutputView(output: controller.externalDisplayOutput)
                case .canvas: SecondaryCanvasPanelView()
                case .guestConnection, .guestLayouts: EmptyView()
                }
            }
        }
    }

    private var keyboard: some View {
        SettingsForm {
            SettingsPaneHeader(.shortcuts)
            SettingsSection(footer: "The palette and your shortcuts run the same commands as the studio's menus and buttons. A shortcut works while Stream is in the background only after you allow it in the shortcut editor.") {
                LabeledContent {
                    Button("Open…") { shortcuts.palettePresented = true }
                } label: {
                    SettingsRowLabel(title: "Command Palette",
                                     subtitle: "Search for any studio action and run it. Press ⇧⌘P anywhere in the studio.")
                }
                LabeledContent {
                    Button("Edit…") { shortcuts.editorPresented = true }
                } label: {
                    SettingsRowLabel(title: "Keyboard Shortcuts",
                                     subtitle: "Choose the keys that run each studio action.")
                }
            }
        }
    }

    private var diagnostics: some View {
        SettingsForm {
            SettingsPaneHeader(.diagnostics)
            SettingsSection(footer: "Shows connection health, bitrate and frame rate over Program.") {
                Toggle("Show Stream Stats in the Studio Window", isOn: $showStatusStrip)
            }
            StudioDiagnosticsView(stream: controller)
        }
    }
}

/// Outputs › Virtual Camera, with whether the camera is running.
private struct VirtualCameraLink: View {
    @ObservedObject var output: VirtualCameraOutputController

    var body: some View {
        let page = SettingsSubpage.virtualCamera
        SettingsLink(page.title, subtitle: page.subtitle, systemImage: page.systemImage, tint: page.tint,
                     detail: output.isActive ? "On" : "Off", value: page)
    }
}

/// Outputs › External Display, with whether the display feed is running.
private struct ExternalDisplayLink: View {
    @ObservedObject var output: ExternalDisplayOutputController

    var body: some View {
        let page = SettingsSubpage.display
        SettingsLink(page.title, subtitle: page.subtitle, systemImage: page.systemImage, tint: page.tint,
                     detail: output.isActive ? "On" : "Off", value: page)
    }
}

/// Waits at the bottom of the detail while the draft-backed groups (video,
/// audio device, capture privacy) hold edits that have not been applied.
/// Persists and applies only when the draft is valid (W04: validate before
/// applying; reverting leaves the active state untouched).
private struct SettingsApplyBar: View {
    @ObservedObject var session: SettingsSession
    /// Apply and Revert route through the W05 command layer like every
    /// studio action.
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    private var explanation: String {
        if let error = session.blockingErrors.first { return error }
        return session.isOutputActive
            ? "An output is running, so some of these changes start with the next session."
            : "Video, audio device and capture privacy changes take effect when you apply them."
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: session.blockingErrors.isEmpty ? "circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: session.blockingErrors.isEmpty ? 8 : 13))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Changes Not Applied")
                    .studioTextStyle(.body, weight: .semibold)
                // No `fixedSize` here: in a split view column's fixed chrome
                // it makes the whole split view take its ideal height, which
                // pushes this bar below the window.
                Text(explanation)
                    .studioTextStyle(.callout)
                    .foregroundStyle(.studioSecondary)
                    .lineLimit(3)
            }
            Spacer(minLength: 12)
            Button("Revert") { dispatcher.execute(.revertSettings) }
                .studioGlassAction()
                .help("Discard every edit that has not been applied")
            Button("Apply") { dispatcher.execute(.applySettings) }
                .disabled(!session.canApply)
                .modifier(StudioGlassButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .help(session.blockingErrors.isEmpty
                      ? "Save and apply the edited settings"
                      : session.blockingErrors.joined(separator: "\n"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background { StudioCardSurface() }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changes not applied")
    }
}

/// Presents Settings as a modal with standard AppKit window controls.
struct StudioSettingsWindow<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var onWillOpen: (() -> Void)? = nil
    var onDidClose: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        if let parent = view.window { coordinator.parentWindow = parent }
        coordinator.onDidClose = onDidClose
        guard isPresented else {
            coordinator.window?.close()
            return
        }
        guard coordinator.window == nil else { return }
        onWillOpen?()
        let window = SettingsNavigationWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Settings"
        // A stable handle: the title follows the page that is showing.
        window.identifier = NSUserInterfaceItemIdentifier("studio.settings")
        window.toolbarStyle = .unified
        window.appearance = view.window?.effectiveAppearance ?? NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        // The page is a split view with a toolbar; bridging lets it own this
        // window's toolbar and title, so the title follows the page shown.
        let host = NSHostingController(rootView: content())
        host.sceneBridgingOptions = [.all]
        window.contentViewController = host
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
        coordinator.onDidClose = nil
        coordinator.window?.close()
    }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        var window: NSWindow?
        weak var parentWindow: NSWindow?
        var dismiss: (() -> Void)?
        var onDidClose: (() -> Void)?

        func windowWillClose(_ notification: Notification) {
            if NSApp.modalWindow === window { NSApp.stopModal() }
            window = nil
            let closeCallback = onDidClose
            let parent = parentWindow
            DispatchQueue.main.async { [weak self, weak parent] in
                self?.dismiss?()
                if let parent, parent.isVisible {
                    parent.makeKeyAndOrderFront(nil)
                }
                closeCallback?()
            }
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
