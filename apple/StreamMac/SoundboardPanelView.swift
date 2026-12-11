import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A03 (issue #98): the Sound settings group — soundboard pads, the staged
/// scene's bound sounds, and music playlists. Every action routes through
/// the W05 dispatcher: structural edits write the persisted soundboard
/// document (immediate, autosaved), transport fires the ONE shared playback
/// instance per pad/playlist, and scene-sound bindings stage/Take/undo like
/// any scene content.
///
/// The page is a settings form: the pad grid is one row of the Soundboard
/// section, each scene sound and each playlist is a short run of rows, and
/// the playlists come last because their track lists are the long part.
///
/// Missing files never fail silently: a pad/track/binding whose clip can't be
/// opened shows the engine's error and offers relink (a new bookmark — the
/// item's identity, channel, and level survive).
struct SoundboardPanelView: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var soundboardStore: SoundboardStore
    @EnvironmentObject private var soundboard: SoundboardController
    @EnvironmentObject private var previewProgram: PreviewProgramModel

    @State private var addPadPresented = false
    @State private var relinkPad: SoundPad?
    @State private var editingPad: SoundPad?
    @State private var addTracksPlaylist: MusicPlaylist?
    @State private var renamePlaylist: MusicPlaylist?
    @State private var draftName = ""
    @State private var addSceneSoundPresented = false
    @State private var newSceneSoundRule: SceneSoundRule = .enter
    @State private var relinkBinding: SceneSoundBinding?

    var body: some View {
        SettingsForm {
            SettingsPaneHeader(.sound)
            padsSection
            sceneSoundsSection
            musicSection
            ForEach(soundboardStore.playlists) { playlist in
                PlaylistSectionsView(playlist: playlist,
                                     state: soundboard.playlistStates[playlist.id]
                                         ?? SoundboardController.PlaylistPlaybackState(),
                                     onAddTracks: { addTracksPlaylist = playlist },
                                     onRename: {
                                         draftName = playlist.name
                                         renamePlaylist = playlist
                                     })
            }
        }
        .fileImporter(isPresented: $addPadPresented,
                      allowedContentTypes: [.audio]) { result in
            guard case .success(let url) = result,
                  let pad = SoundPad.make(pickedFile: url) else { return }
            dispatcher.execute(.addSoundPad(pad))
        }
        .fileImporter(isPresented: relinkPadPresented,
                      allowedContentTypes: [.audio]) { result in
            guard let relinkPad, case .success(let url) = result,
                  let payload = MediaSourceFactory.payload(forPickedFile: url) else { return }
            var pad = relinkPad
            // Hot-swap: only the file identity changes — pad ID, channel,
            // color, policy, and volume all survive.
            pad.assetIdentifier = nil
            pad.bookmarkData = payload.bookmarkData
            pad.fileName = payload.fileName
            dispatcher.execute(.updateSoundPad(pad))
            self.relinkPad = nil
        }
        .fileImporter(isPresented: addTracksPresented,
                      allowedContentTypes: [.audio],
                      allowsMultipleSelection: true) { result in
            guard let addTracksPlaylist, case .success(let urls) = result else { return }
            var playlist = addTracksPlaylist
            playlist.tracks.append(contentsOf: urls.compactMap { MusicTrack.make(pickedFile: $0) })
            dispatcher.execute(.updateMusicPlaylist(playlist))
            self.addTracksPlaylist = nil
        }
        .fileImporter(isPresented: $addSceneSoundPresented,
                      allowedContentTypes: [.audio]) { result in
            guard case .success(let url) = result,
                  let binding = SceneSoundBinding.make(pickedFile: url,
                                                       rule: newSceneSoundRule) else { return }
            updateSceneBindings { $0.append(binding) }
        }
        .fileImporter(isPresented: relinkBindingPresented,
                      allowedContentTypes: [.audio]) { result in
            guard let relinkBinding, case .success(let url) = result,
                  let payload = MediaSourceFactory.payload(forPickedFile: url) else { return }
            updateSceneBindings { bindings in
                guard let index = bindings.firstIndex(where: { $0.id == relinkBinding.id })
                else { return }
                bindings[index].assetIdentifier = nil
                bindings[index].bookmarkData = payload.bookmarkData
                bindings[index].fileName = payload.fileName
            }
            self.relinkBinding = nil
        }
        .alert("Rename Playlist", isPresented: renamePresented) {
            TextField("Name", text: $draftName)
            Button("Rename") {
                if let renamePlaylist {
                    let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        var playlist = renamePlaylist
                        playlist.name = trimmed
                        dispatcher.execute(.updateMusicPlaylist(playlist))
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Soundboard pads

    private var padsSection: some View {
        SettingsSection("Soundboard", footer: padsFooter) {
            if soundboardStore.pads.isEmpty {
                SettingsEmptyRow("No pads yet.")
            } else {
                padGrid
            }
            LabeledContent {
                Button("Choose File…") { addPadPresented = true }
                    .help("Add an audio file as a soundboard pad")
                    .accessibilityLabel("Add a pad from an audio file")
            } label: {
                SettingsRowLabel(title: "Add a Pad", subtitle: "Choose the audio file the pad plays.")
            }
            LabeledContent {
                Button("Stop All") { dispatcher.execute(.stopAllSoundEffects) }
                    .help("Stop all sound effects (pads and scene stingers)")
                    .accessibilityLabel("Stop all sound effects")
            } label: {
                SettingsRowLabel(title: "Stop All Sound Effects",
                                 subtitle: "Silences every pad and every scene stinger that is playing. Music and ambient beds keep playing.")
            }
        }
    }

    private var padsFooter: String {
        if soundboardStore.pads.isEmpty {
            return "A pad plays its sound into the program mix each time you click it. Add your first pad from an audio file."
        }
        return "Click a pad to play it into the program mix. Control-click a pad to edit it, stop it, relink its audio file or remove it."
    }

    /// The pads, as the content of one form row. The editor popover hangs off
    /// the grid, where the pad being edited is.
    private var padGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
            ForEach(soundboardStore.pads) { pad in
                PadButtonView(pad: pad,
                              isPlaying: soundboard.playingPadIDs.contains(pad.id),
                              status: soundboard.padStatuses[pad.id],
                              onTrigger: { dispatcher.execute(.triggerSoundPad(pad.id)) },
                              onEdit: { editingPad = pad })
                .contextMenu {
                    Button("Edit Pad…") { editingPad = pad }
                    Button("Stop") { dispatcher.execute(.stopSoundPad(pad.id)) }
                    Button("Relink Audio File…") { relinkPad = pad }
                    Divider()
                    Button("Remove Pad", role: .destructive) {
                        dispatcher.execute(.removeSoundPad(pad.id))
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .studioPopover(item: $editingPad) { pad in
            PadEditorView(pad: pad,
                          onRelink: {
                              relinkPad = pad
                              editingPad = nil
                          })
        }
    }

    // MARK: - Scene sounds

    @ViewBuilder
    private var sceneSoundsSection: some View {
        if let scene = previewProgram.stagedScene {
            SettingsSection("Scene Sounds",
                            footer: "These sounds belong to “\(scene.name)”, the scene staged in Preview. An enter or exit stinger plays once when the scene goes to Program or leaves it, and an ambient bed loops while the scene is on Program. Changes reach Program when you take the scene.") {
                if scene.soundBindings.isEmpty {
                    SettingsEmptyRow("No sounds on this scene yet.")
                }
                ForEach(scene.soundBindings) { binding in
                    SceneSoundRowView(binding: binding,
                                      errorMessage: soundboard.sceneSoundErrors[binding.id],
                                      onRelink: { relinkBinding = binding })
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        Picker("Rule", selection: $newSceneSoundRule) {
                            ForEach(SceneSoundRule.allCases, id: \.self) { rule in
                                Text(rule.displayName).tag(rule)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Rule for the new scene sound")
                        Button("Choose File…") { addSceneSoundPresented = true }
                            .accessibilityLabel("Add a scene sound from an audio file")
                    }
                } label: {
                    SettingsRowLabel(title: "Add a Sound",
                                     subtitle: "Choose when it plays, then choose its audio file.")
                }
            }
        } else {
            SettingsSection("Scene Sounds",
                            footer: "Stage a scene in Preview to give it sounds that play when it goes to Program or leaves it.") {
                SettingsEmptyRow("No scene is staged in Preview.")
            }
        }
    }

    // MARK: - Music playlists

    /// Opens the music part of the page; each playlist follows as its own
    /// pair of sections.
    private var musicSection: some View {
        SettingsSection("Music", footer: musicFooter) {
            if soundboardStore.playlists.isEmpty {
                SettingsEmptyRow("No playlists yet.")
            }
            LabeledContent {
                Button("Add Playlist") {
                    let playlist = MusicPlaylist(name: "Playlist \(soundboardStore.playlists.count + 1)")
                    dispatcher.execute(.addMusicPlaylist(playlist))
                }
                .help("Add a music playlist (one mix channel per playlist)")
            } label: {
                SettingsRowLabel(title: "New Playlist",
                                 subtitle: "Add a playlist, then choose the audio files it plays.")
            }
        }
    }

    private var musicFooter: String {
        if soundboardStore.playlists.isEmpty {
            return "A playlist plays a list of audio files into the program mix, one after another. Each playlist has its own mixer channel."
        }
        return "Each playlist has its own mixer channel, whichever track is playing."
    }

    // MARK: - Helpers

    /// Scene-sound edits write the STAGED scene's bindings through the
    /// dispatcher (scene content: staged, Taken, reverted, undoable).
    private func updateSceneBindings(_ edit: (inout [SceneSoundBinding]) -> Void) {
        guard let scene = previewProgram.stagedScene else { return }
        var bindings = scene.soundBindings
        edit(&bindings)
        dispatcher.execute(.setSceneSoundBindings(bindings, in: nil))
    }

    private var relinkPadPresented: Binding<Bool> {
        Binding(get: { relinkPad != nil },
                set: { if !$0 { relinkPad = nil } })
    }

    private var addTracksPresented: Binding<Bool> {
        Binding(get: { addTracksPlaylist != nil },
                set: { if !$0 { addTracksPlaylist = nil } })
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renamePlaylist != nil },
                set: { if !$0 { renamePlaylist = nil } })
    }

    private var relinkBindingPresented: Binding<Bool> {
        Binding(get: { relinkBinding != nil },
                set: { if !$0 { relinkBinding = nil } })
    }
}

/// A program gain as the percentage a volume row shows (1 = 100%).
private func soundVolumeText(_ volume: Double) -> String {
    "\(Int((volume * 100).rounded()))%"
}

// MARK: - Pad button + editor

/// One soundboard pad: colored button with icon + name, lit while playing,
/// badged on error. Tap fires the pad into the program mix.
private struct PadButtonView: View {
    let pad: SoundPad
    let isPlaying: Bool
    let status: MediaSourceStatus?
    let onTrigger: () -> Void
    let onEdit: () -> Void

    private var color: Color {
        let components = HexColor.components(pad.colorHex)
        return Color(red: components.red, green: components.green, blue: components.blue)
    }

    var body: some View {
        Button(action: onTrigger) {
            VStack(spacing: 4) {
                Image(systemName: pad.systemImage)
                    .studioTextStyle(.title3)
                Text(pad.name)
                    .studioTextStyle(.caption, weight: .medium)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .padding(4)
            .background(color.opacity(isPlaying ? 0.9 : 0.35),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if status?.phase == .error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(4)
                }
            }
        }
        .buttonStyle(.plain)
        .help(status?.phase == .error
              ? (status?.errorMessage ?? "This pad can't play its audio file. Relink the file.")
              : "\(pad.name) — \(pad.triggerPolicy.displayName)\(pad.loops ? ", loops" : "")")
    }
}

/// The pad's edit popover: name, color, icon, trigger policy, loop, and
/// per-pad program volume. Every change dispatches `.updateSoundPad`
/// (persisted in the soundboard document).
private struct PadEditorView: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    let pad: SoundPad
    let onRelink: () -> Void

    private static let colorPresets = ["#FF9500", "#FF3B30", "#34C759", "#0A84FF",
                                       "#BF5AF2", "#FFD60A", "#64D2FF", "#FF9F0A"]
    private static let iconChoices = ["speaker.wave.2.fill", "bell.fill", "burst.fill",
                                      "hands.clap.fill", "party.popper.fill", "star.fill",
                                      "music.note", "music.note.list", "mic.fill", "guitars.fill"]

    var body: some View {
        Form {
            TextField("Name", text: binding(\.name))
            LabeledContent("Color") {
                HStack(spacing: 4) {
                    ForEach(Self.colorPresets, id: \.self) { hex in
                        let components = HexColor.components(hex)
                        Button {
                            update { $0.colorHex = hex }
                        } label: {
                            Circle()
                                .fill(Color(red: components.red, green: components.green,
                                            blue: components.blue))
                                .frame(width: 20, height: 20)
                                .overlay {
                                    if hex == pad.colorHex {
                                        Image(systemName: "checkmark")
                                            .studioTextStyle(.caption2, weight: .bold)
                                            .foregroundStyle(.white)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .help(colorName(hex))
                        .accessibilityLabel("\(pad.name) pad color: \(colorName(hex))")
                        .accessibilityValue(hex == pad.colorHex ? "Selected" : "Not selected")
                    }
                }
            }
            Picker("Icon", selection: binding(\.systemImage)) {
                ForEach(Self.iconChoices, id: \.self) { icon in
                    Image(systemName: icon).tag(icon)
                }
            }
            .pickerStyle(.palette)
            Picker("Retrigger", selection: binding(\.triggerPolicy)) {
                ForEach(PadTriggerPolicy.allCases, id: \.self) { policy in
                    Text(policy.displayName).tag(policy)
                }
            }
            .pickerStyle(.segmented)
            Toggle("Loop", isOn: binding(\.loops))
            LabeledContent("Volume") {
                Slider(value: binding(\.volume), in: 0...2)
                    .accessibilityLabel("\(pad.name) pad volume")
                    .accessibilityValue(StudioGainAccessibility.value(pad.volume))
            }
            LabeledContent {
                Button("Relink…", action: onRelink)
                    .accessibilityLabel("Relink Audio File")
            } label: {
                SettingsRowLabel(title: "Audio File", subtitle: pad.fileName ?? "No file linked.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 320)
        .padding(8)
    }

    private func colorName(_ hex: String) -> String {
        switch hex {
        case "#FF9500": "Orange"
        case "#FF3B30": "Red"
        case "#34C759": "Green"
        case "#0A84FF": "Blue"
        case "#BF5AF2": "Purple"
        case "#FFD60A": "Yellow"
        case "#64D2FF": "Cyan"
        case "#FF9F0A": "Amber"
        default: hex
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<SoundPad, T>) -> Binding<T> {
        Binding(get: { pad[keyPath: keyPath] },
                set: { newValue in update { $0[keyPath: keyPath] = newValue } })
    }

    private func update(_ edit: (inout SoundPad) -> Void) {
        var pad = pad
        edit(&pad)
        dispatcher.execute(.updateSoundPad(pad))
    }
}

// MARK: - Playlist sections

/// One music playlist, as two sections. The first is named after the
/// playlist: the current track with transport (previous/play-pause/stop/
/// next), volume, repeat, shuffle, and renaming or removing the playlist.
/// The second is its track list. One mix channel per playlist — track
/// changes never re-key it.
private struct PlaylistSectionsView: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher

    let playlist: MusicPlaylist
    let state: SoundboardController.PlaylistPlaybackState
    let onAddTracks: () -> Void
    let onRename: () -> Void

    private var currentTrack: MusicTrack? {
        playlist.tracks.indices.contains(state.trackIndex) ? playlist.tracks[state.trackIndex] : nil
    }

    private var trackCount: String {
        switch playlist.tracks.count {
        case 0: "This playlist has no tracks yet."
        case 1: "This playlist has 1 track."
        default: "This playlist has \(playlist.tracks.count) tracks."
        }
    }

    var body: some View {
        SettingsSection(playlist.name) {
            Group {
                transportRow
                if state.phase == .error {
                    SettingsNotice(state.errorMessage ?? "A track can't be played. Relink it in the track list below.",
                                   kind: .error)
                }
                SettingsSliderRow(title: "Volume",
                                  accessibilityLabel: "\(playlist.name) playlist volume",
                                  value: volumeBinding, range: 0...2, step: 0.01,
                                  valueText: soundVolumeText(playlist.volume),
                                  accessibilityValue: StudioGainAccessibility.value(playlist.volume))
                Picker("Repeat", selection: repeatBinding) {
                    ForEach(PlaylistRepeatMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Toggle("Shuffle", isOn: shuffleBinding)
                LabeledContent {
                    HStack(spacing: 8) {
                        Button("Rename…", action: onRename)
                            .accessibilityLabel("Rename playlist \(playlist.name)")
                        Button("Remove", role: .destructive) {
                            dispatcher.execute(.removeMusicPlaylist(playlist.id))
                        }
                        .accessibilityLabel("Remove playlist \(playlist.name)")
                    }
                } label: {
                    SettingsRowLabel(title: "Playlist", subtitle: trackCount)
                }
            }
            .contextMenu { playlistMenu }
        }
        SettingsSection("Tracks in \(playlist.name)") {
            Group {
                if playlist.tracks.isEmpty {
                    SettingsEmptyRow("No tracks yet.")
                }
                ForEach(Array(playlist.tracks.enumerated()), id: \.element.id) { index, track in
                    trackRow(track, isCurrent: index == state.trackIndex && state.phase != .idle)
                }
                LabeledContent {
                    Button("Choose Files…", action: onAddTracks)
                        .accessibilityLabel("Add tracks to \(playlist.name)")
                } label: {
                    SettingsRowLabel(title: "Add Tracks", subtitle: "You can choose several audio files at once.")
                }
            }
            .contextMenu { playlistMenu }
        }
    }

    /// The same two actions wherever the playlist is Control-clicked.
    @ViewBuilder
    private var playlistMenu: some View {
        Button("Rename Playlist…", action: onRename)
        Divider()
        Button("Remove Playlist", role: .destructive) {
            dispatcher.execute(.removeMusicPlaylist(playlist.id))
        }
    }

    /// The current track and its position, with the transport at the
    /// trailing edge.
    private var transportRow: some View {
        LabeledContent {
            HStack(spacing: 6) {
                transportButton("backward.fill", help: "Previous track",
                                label: "Previous track in \(playlist.name)") {
                    dispatcher.execute(.playlistPrevious(playlist.id))
                }
                transportButton(state.isPlaying ? "pause.fill" : "play.fill",
                                help: state.isPlaying ? "Pause" : "Play",
                                label: "\(state.isPlaying ? "Pause" : "Play") playlist \(playlist.name)") {
                    dispatcher.execute(state.isPlaying
                                       ? .playlistPause(playlist.id)
                                       : .playlistPlay(playlist.id))
                }
                transportButton("stop.fill", help: "Stop and return to the start of the track",
                                label: "Stop playlist \(playlist.name) and rewind track") {
                    dispatcher.execute(.playlistStop(playlist.id))
                }
                transportButton("forward.fill", help: "Next track",
                                label: "Next track in \(playlist.name)") {
                    dispatcher.execute(.playlistNext(playlist.id))
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(currentTrack?.name ?? "No Track")
                    .lineLimit(1)
                if currentTrack != nil {
                    Text("\(format(state.positionSeconds)) / \(format(state.durationSeconds))")
                        .studioTextStyle(.callout).monospacedDigit()
                        .foregroundStyle(.studioSecondary)
                }
            }
        }
    }

    private func transportButton(_ systemImage: String, help: String, label: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 18)
        }
        .help(help)
        .accessibilityLabel(label)
    }

    /// One track: a marker while it is the current one, its name, and its
    /// relink and remove buttons.
    private func trackRow(_ track: MusicTrack, isCurrent: Bool) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Button("Relink…") { relink(track) }
                    .help("Relink this track's audio file")
                    .accessibilityLabel("Relink \(track.name)")
                Button("Remove", role: .destructive) {
                    updatePlaylist { $0.tracks.removeAll { $0.id == track.id } }
                }
                .help("Remove from playlist")
                .accessibilityLabel("Remove \(track.name) from \(playlist.name)")
            }
        } label: {
            HStack(spacing: 8) {
                Group {
                    if isCurrent {
                        Image(systemName: state.isPlaying ? "play.circle.fill" : "circle.fill")
                            .foregroundStyle(state.isPlaying ? Color.green : Color.secondary)
                            .accessibilityLabel(state.isPlaying ? "Playing" : "Current track")
                    } else {
                        Color.clear
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: 16, height: 16)
                Text(track.name)
                    .lineLimit(1)
            }
        }
    }

    /// Relink replaces a track's bookmark in place (the playlist's channel
    /// and the track's position in the list survive).
    private func relink(_ track: MusicTrack) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let replacement = MusicTrack.make(pickedFile: url) else { return }
        updatePlaylist { playlist in
            guard let index = playlist.tracks.firstIndex(where: { $0.id == track.id }) else { return }
            playlist.tracks[index].assetIdentifier = nil
            playlist.tracks[index].bookmarkData = replacement.bookmarkData
            playlist.tracks[index].fileName = replacement.fileName
        }
    }

    private var volumeBinding: Binding<Double> {
        Binding(get: { playlist.volume },
                set: { newValue in updatePlaylist { $0.volume = newValue } })
    }

    private var repeatBinding: Binding<PlaylistRepeatMode> {
        Binding(get: { playlist.repeatMode },
                set: { newValue in updatePlaylist { $0.repeatMode = newValue } })
    }

    private var shuffleBinding: Binding<Bool> {
        Binding(get: { playlist.isShuffled },
                set: { newValue in updatePlaylist { $0.isShuffled = newValue } })
    }

    private func updatePlaylist(_ edit: (inout MusicPlaylist) -> Void) {
        var playlist = playlist
        edit(&playlist)
        dispatcher.execute(.updateMusicPlaylist(playlist))
    }

    private func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Scene sound rows

/// One scene-sound binding on the staged scene, as a short run of rows: its
/// name with Remove, when it plays, its volume, any playback error, and its
/// audio file with Relink. Edits write the whole binding list through
/// `.setSceneSoundBindings` (scene content).
private struct SceneSoundRowView: View {
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var previewProgram: PreviewProgramModel

    let binding: SceneSoundBinding
    let errorMessage: String?
    let onRelink: () -> Void

    var body: some View {
        LabeledContent {
            Button("Remove", role: .destructive) {
                updateBindings { $0.removeAll { $0.id == binding.id } }
            }
            .help("Remove this scene sound")
            .accessibilityLabel("Remove scene sound \(binding.name)")
        } label: {
            Text(binding.name)
        }
        Picker("Plays", selection: ruleBinding) {
            ForEach(SceneSoundRule.allCases, id: \.self) { rule in
                Text(rule.displayName).tag(rule)
            }
        }
        .accessibilityLabel("Rule for \(binding.name)")
        .padding(.leading, 16)
        SettingsSliderRow(title: "Volume",
                          accessibilityLabel: "\(binding.name) scene sound volume",
                          value: volumeBinding, range: 0...2, step: 0.01,
                          valueText: soundVolumeText(binding.volume),
                          accessibilityValue: StudioGainAccessibility.value(binding.volume))
            .padding(.leading, 16)
        if let errorMessage {
            SettingsNotice(errorMessage, kind: .error)
                .padding(.leading, 16)
        }
        LabeledContent {
            Button("Relink…", action: onRelink)
                .help("Relink this sound's audio file")
                .accessibilityLabel("Relink scene sound \(binding.name)")
        } label: {
            SettingsRowLabel(title: "Audio File", subtitle: binding.fileName ?? "No file linked.")
        }
        .padding(.leading, 16)
    }

    private var ruleBinding: Binding<SceneSoundRule> {
        Binding(get: { binding.rule },
                set: { newValue in
                    updateBindings { bindings in
                        guard let index = bindings.firstIndex(where: { $0.id == binding.id })
                        else { return }
                        bindings[index].rule = newValue
                    }
                })
    }

    private var volumeBinding: Binding<Double> {
        Binding(get: { binding.volume },
                set: { newValue in
                    updateBindings { bindings in
                        guard let index = bindings.firstIndex(where: { $0.id == binding.id })
                        else { return }
                        bindings[index].volume = newValue
                    }
                })
    }

    private func updateBindings(_ edit: (inout [SceneSoundBinding]) -> Void) {
        guard let scene = previewProgram.stagedScene else { return }
        var bindings = scene.soundBindings
        edit(&bindings)
        dispatcher.execute(.setSceneSoundBindings(bindings, in: nil))
    }
}
