import AppKit
import SwiftUI
import StreamCore

struct StudioPaletteAction: Identifiable {
    let id: String
    let title: String
    let category: String
    let command: StudioCommand?
    var unavailableReason: String?
    var sourceKind: String? = nil
    var sourceAvailable: Bool? = nil
    var requiresConfirmation = false
    var target: StudioControlTarget? = nil
    var kind: String? = nil
    var scope: String? = nil
    var bindingIntent: String? = nil
}

extension StudioCommandDispatcher {
    /// Rebuilt at invocation time: mappings follow UUIDs through rename and
    /// reorder; layer toggles always use the latest staged visibility.
    func paletteActions(scenes: [Scene], sources: [SourceDefinition], stagedScene: Scene?, includeMacros: Bool = true) -> [StudioPaletteAction] {
        var result: [StudioPaletteAction] = []
        func add(_ id: String, _ title: String, _ category: String, _ command: StudioCommand) {
            result.append(StudioPaletteAction(id: id, title: title, category: category,
                                              command: command, unavailableReason: availabilityError(for: command)?.description))
        }
        add("studio.take", "Take Preview to Program", "Studio", .take)
        add("studio.revert", "Revert Preview", "Studio", .revert)
        add("studio.directLive.enable", "Enable Direct Live Editing", "Studio", .setDirectLiveEditing(true))
        add("studio.directLive.disable", "Enable Preview / Program Editing", "Studio", .setDirectLiveEditing(false))
        for (id, title, offset) in [("scene.runNext", "Next Scene", 1), ("scene.runPrevious", "Previous Scene", -1)] {
            if let index = scenes.firstIndex(where: { $0.id == state.programSceneID }), scenes.indices.contains(index + offset) {
                add(id, title, "Scenes", .runScene(scenes[index + offset].id))
            } else {
                result.append(.init(id: id, title: title, category: "Scenes", command: nil, unavailableReason: "No adjacent program scene in this direction."))
            }
        }
        let selectedID = state.stagedSceneID
        if let index = scenes.firstIndex(where: { $0.id == selectedID }) {
            if index + 1 < scenes.count { add("studio.scene.next", "Select Next Scene", "Scenes", .selectScene(scenes[index + 1].id)) }
            else { result.append(.init(id: "studio.scene.next", title: "Select Next Scene", category: "Scenes", command: nil, unavailableReason: "There is no next scene.")) }
            if index > 0 { add("studio.scene.previous", "Select Previous Scene", "Scenes", .selectScene(scenes[index - 1].id)) }
            else { result.append(.init(id: "studio.scene.previous", title: "Select Previous Scene", category: "Scenes", command: nil, unavailableReason: "There is no previous scene.")) }
        } else {
            result.append(.init(id: "studio.scene.next", title: "Select Next Scene", category: "Scenes", command: nil, unavailableReason: "Select a scene first."))
            result.append(.init(id: "studio.scene.previous", title: "Select Previous Scene", category: "Scenes", command: nil, unavailableReason: "Select a scene first."))
        }
        add("output.stream.toggle", state.stream.isActive ? "Stop All Local Publishing" : "Go Live", "Output", state.stream.isActive ? .stopStream : .startStream)
        add("output.stream.start", "Start Stream", "Output", .startStream)
        add("output.stream.stop", "Stop All Local Publishing", "Output", .stopStream)
        result += controllerDestinationActions()
        add("output.record.start", "Start Recording", "Output", .startRecording)
        add("output.record.stop", "Stop Recording", "Output", .stopRecording)
        add("output.record.pause", "Pause Recording", "Output", .pauseRecording)
        add("output.record.resume", "Resume Recording", "Output", .resumeRecording)
        add("output.record.split", "Start New Recording File", "Output", .startNewRecordingFile)
        add("output.record.marker", "Add Recording Marker", "Output", .addRecordingMarker("Chapter"))
        add("output.rehearsal.start", "Begin Local Rehearsal", "Output", .startRehearsal)
        add("output.rehearsal.stop", "End Local Rehearsal", "Output", .stopRehearsal)
        add("output.preview.start", "Start Preview", "Output", .startPreview)
        add("output.preview.stop", "Stop Preview", "Output", .stopPreview)
        add("rundown.play", "Play Rundown", "Rundown", .rundownPlay)
        add("rundown.pause", "Pause Rundown", "Rundown", .rundownPause)
        add("rundown.stop", "Stop Rundown", "Rundown", .rundownStop)
        add("rundown.skip", "Skip Rundown Cue", "Rundown", .rundownSkip)
        for (index, entry) in rundown.document.entries.enumerated() {
            let name = scenes.first { $0.id.rawValue == entry.cue.sceneID }?.name ?? "Missing Scene"
            add("rundown.cue.\(entry.id.uuidString).run", "Take Rundown Cue \(index + 1) — \(name)", "Rundown", .runRundownCue(entry.id))
        }
        add("settings.open", "Open Settings", "Application", .openSettings(nil))
        add("audio.monitor.toggle", state.monitoringEnabled ? "Disable Monitoring" : "Enable Monitoring", "Audio", .setMonitoringEnabled(!state.monitoringEnabled))
        let mic = AudioChannelID.microphone(deviceUID: nil)
        add("audio.microphone.mute", state.mixer.channelMutes[mic.label] == true ? "Unmute Microphone" : "Mute Microphone", "Audio", .setChannelMuted(mic, state.mixer.channelMutes[mic.label] != true))
        add("audio.microphone.mute.on", "Mute Microphone", "Audio", .setChannelMuted(mic, true))
        add("audio.microphone.mute.off", "Unmute Microphone", "Audio", .setChannelMuted(mic, false))
        func addAudioUnitActions(prefix: String, channel: AudioChannelID, name: String) {
            let current = state.fxChain(forLabel: channel.label)
            let sections: [(String, String, WritableKeyPath<ChannelFXChain, Bool>)] = [
                ("highPass", "High-Pass", \.highPass.isEnabled), ("noiseGate", "Noise Gate", \.noiseGate.isEnabled),
                ("equalizer", "Equalizer", \.equalizer.isEnabled), ("compressor", "Compressor", \.compressor.isEnabled),
                ("limiter", "Limiter", \.limiter.isEnabled)]
            for (id, title, key) in sections {
                var toggled = current; toggled[keyPath: key].toggle()
                var bypassed = current; bypassed[keyPath: key] = false
                var enabled = current; enabled[keyPath: key] = true
                let base = "\(prefix).effects.\(id).bypass"
                add(base, "\(current[keyPath: key] ? "Bypass" : "Enable") \(title) — \(name)", "Audio Effects", .setChannelFXChain(channel, toggled))
                add(base + ".on", "Bypass \(title) — \(name)", "Audio Effects", .setChannelFXChain(channel, bypassed))
                add(base + ".off", "Enable \(title) — \(name)", "Audio Effects", .setChannelFXChain(channel, enabled))
            }
            for (index, slot) in current.audioUnits.enumerated() {
                var chain = current; chain.audioUnits[index].isEnabled.toggle()
                let base = "\(prefix).au.\(slot.id.uuidString).bypass"
                add(base, "\(slot.isEnabled ? "Bypass" : "Enable") \(slot.component.displayName) — \(name)", "Audio Effects", .setChannelFXChain(channel, chain))
                chain.audioUnits[index].isEnabled = false
                add(base + ".on", "Bypass \(slot.component.displayName) — \(name)", "Audio Effects", .setChannelFXChain(channel, chain))
                chain.audioUnits[index].isEnabled = true
                add(base + ".off", "Enable \(slot.component.displayName) — \(name)", "Audio Effects", .setChannelFXChain(channel, chain))
            }
        }
        func addSoundAudio(prefix: String, id: SourceDefinitionID, name: String) {
            let channel = AudioChannelID.media(id)
            add(prefix + ".mute", "Toggle Mute \(name)", "Audio", .setChannelMuted(channel, state.mixer.channelMutes[channel.label] != true))
            add(prefix + ".mute.on", "Mute \(name)", "Audio", .setChannelMuted(channel, true))
            add(prefix + ".mute.off", "Unmute \(name)", "Audio", .setChannelMuted(channel, false))
            addAudioUnitActions(prefix: prefix, channel: channel, name: name)
        }
        addAudioUnitActions(prefix: "audio.microphone", channel: mic, name: "Microphone")
        for overlay in controllerOverlays() {
            let id = overlay.id.rawValue.uuidString
            add("overlay.\(id).visibility", "\(overlay.isVisible ? "Hide" : "Show") Global Overlay \(overlay.name)", "Global Overlays", .setOverlayVisibility(overlay.id, visible: !overlay.isVisible))
            add("overlay.\(id).show", "Show Global Overlay \(overlay.name)", "Global Overlays", .setOverlayVisibility(overlay.id, visible: true))
            add("overlay.\(id).hide", "Hide Global Overlay \(overlay.name)", "Global Overlays", .setOverlayVisibility(overlay.id, visible: false))
            if case .text(let text) = overlay.payload, text.ticker != nil || text.timer?.kind.usesTransport == true {
                add("overlay.\(id).animation.replay", "Replay Global Animation — \(overlay.name)", "Animations", .setOverlayDynamicTransport(overlay.id, .replay))
            }
        }
        for bus in [AudioBus.program, .monitor, .aux] {
            let muted = state.mixer.mutedBuses.contains(bus.rawValue)
            add("audio.bus.\(bus.rawValue).mute", "\(muted ? "Unmute" : "Mute") \(bus.rawValue.capitalized) Bus", "Audio", .setBusMuted(bus, !muted))
            add("audio.bus.\(bus.rawValue).mute.on", "Mute \(bus.rawValue.capitalized) Bus", "Audio", .setBusMuted(bus, true))
            add("audio.bus.\(bus.rawValue).mute.off", "Unmute \(bus.rawValue.capitalized) Bus", "Audio", .setBusMuted(bus, false))
        }
        for storedScene in scenes {
            let scene = stagedScene?.id == storedScene.id ? stagedScene! : storedScene
            let sceneID = scene.id.rawValue.uuidString
            add("scene.\(sceneID).select", "Select \(scene.name)", "Scenes", .selectScene(scene.id))
            add("scene.\(sceneID).run", "Run \(scene.name)", "Scenes", .runScene(scene.id))
            for layer in scene.layers {
                let layerID = layer.id.rawValue.uuidString
                add("scene.\(sceneID).layer.\(layerID).visibility", "\(layer.isVisible ? "Hide" : "Show") \(layer.name) — \(scene.name)",
                    layer.payload.displayName == "Camera" ? "Camera / PIP" : "Layers",
                    .setLayerVisibility(layer.id, visible: !layer.isVisible, in: scene.id))
                add("scene.\(sceneID).layer.\(layerID).show", "Show \(layer.name) — \(scene.name)", "Layers", .setLayerVisibility(layer.id, visible: true, in: scene.id))
                add("scene.\(sceneID).layer.\(layerID).hide", "Hide \(layer.name) — \(scene.name)", "Layers", .setLayerVisibility(layer.id, visible: false, in: scene.id))
                let prefix = "scene.\(sceneID).layer.\(layerID)"
                if layer.payload.isCamera || layer.payload.isScreen {
                    add("\(prefix).source.select", "Select \(layer.payload.isCamera ? "Camera" : "Screen Source") for \(layer.name) — \(scene.name)",
                        layer.payload.isCamera ? "Camera / PIP" : "Screen Sources", .bindLayerSource(layer.id, to: nil, in: scene.id))
                    result[result.count - 1].sourceKind = layer.payload.isCamera ? "camera" : "screen"
                }
                if layer.payload.isCamera, layer.transform.size.width < 1 {
                    add("\(prefix).pip.toggle", "\(layer.isVisible ? "Hide" : "Show") PIP \(layer.name) — \(scene.name)", "Camera / PIP", .setLayerVisibility(layer.id, visible: !layer.isVisible, in: scene.id))
                    add("\(prefix).pip.on", "Show PIP \(layer.name) — \(scene.name)", "Camera / PIP", .setLayerVisibility(layer.id, visible: true, in: scene.id))
                    add("\(prefix).pip.off", "Hide PIP \(layer.name) — \(scene.name)", "Camera / PIP", .setLayerVisibility(layer.id, visible: false, in: scene.id))
                }
                var effects = layer.effectOverrides ?? sources.first(where: { $0.id == layer.sourceID })?.effectDefaults ?? .identity
                effects.isBypassed.toggle()
                add("scene.\(sceneID).layer.\(layerID).effects.bypass", "\(effects.isBypassed ? "Bypass" : "Enable") Visual Effects — \(layer.name)", "Visual Effects", .setLayerSourceEffects(layer.id, effects, in: scene.id))
                if case .text(let text) = layer.payload, text.ticker != nil || text.timer != nil {
                    add("scene.\(sceneID).layer.\(layerID).animation.restart", "Replay Shared Animation — \(layer.name) / \(scene.name)", "Animations", .setDynamicOverlayTransport(layer.id, .replay, in: scene.id))
                    add("scene.\(sceneID).layer.\(layerID).animation.start", "Start Animation — \(layer.name)", "Layers", .setDynamicOverlayTransport(layer.id, .start, in: scene.id))
                    add("scene.\(sceneID).layer.\(layerID).animation.pause", "Pause Animation — \(layer.name)", "Layers", .setDynamicOverlayTransport(layer.id, .pause, in: scene.id))
                }
                var audio = layer.audio
                audio.isMuted.toggle()
                add("scene.\(sceneID).layer.\(layerID).mute", "\(audio.isMuted ? "Mute" : "Unmute") \(layer.name) — \(scene.name)", "Audio", .setLayerAudio(layer.id, audio, in: scene.id))
            }
            for group in scene.groups {
                let members = scene.layers.filter { $0.groupID == group.id }
                let anyVisible = members.contains { $0.isVisible }
                let prefix = "scene.\(sceneID).group.\(group.id.rawValue.uuidString)"
                add("\(prefix).visibility", "\(anyVisible ? "Hide" : "Show") Group \(group.name) — \(scene.name)", "Layers", .setGroupVisibility(group.id, visible: !anyVisible, in: scene.id))
                add("\(prefix).show", "Show Group \(group.name) — \(scene.name)", "Layers", .setGroupVisibility(group.id, visible: true, in: scene.id))
                add("\(prefix).hide", "Hide Group \(group.name) — \(scene.name)", "Layers", .setGroupVisibility(group.id, visible: false, in: scene.id))
            }
        }
        for source in sources where source.payload.isMedia {
            let id = source.id.rawValue.uuidString
            add("media.\(id).play", "Play \(source.name)", "Media", .mediaPlay(source.id))
            add("media.\(id).pause", "Pause \(source.name)", "Media", .mediaPause(source.id))
            add("media.\(id).stop", "Stop \(source.name)", "Media", .mediaStop(source.id))
            add("media.\(id).restart", "Restart \(source.name)", "Media", .mediaRestart(source.id))
            let channel = AudioChannelID.media(source.id)
            add("media.\(id).mute", "Toggle Mute \(source.name)", "Audio", .setChannelMuted(channel, state.mixer.channelMutes[channel.label] != true))
            add("media.\(id).mute.on", "Mute \(source.name)", "Audio", .setChannelMuted(channel, true))
            add("media.\(id).mute.off", "Unmute \(source.name)", "Audio", .setChannelMuted(channel, false))
            addAudioUnitActions(prefix: "media.\(id)", channel: channel, name: source.name)
        }
        for source in sources where source.payload.isPDF {
            let id = source.id.rawValue.uuidString
            add("pdf.\(id).next", "Next PDF Page — \(source.name)", "PDF", .pdfNextPage(source.id))
            add("pdf.\(id).previous", "Previous PDF Page — \(source.name)", "PDF", .pdfPreviousPage(source.id))
            add("pdf.\(id).first", "First PDF Page — \(source.name)", "PDF", .pdfGoToPage(source.id, page: 0))
            add("pdf.\(id).goto", "Jump to PDF Page — \(source.name)", "PDF", .pdfGoToPage(source.id, page: 0))
        }
        for source in sources {
            if case .appAudio = source.payload { continue } // An audio-only source has no visual effect path.
            var effects = source.effectDefaults ?? .identity; effects.isBypassed.toggle()
            add("source.\(source.id.rawValue.uuidString).effects.bypass", "\(effects.isBypassed ? "Bypass" : "Enable") Shared Source Effects — \(source.name)", "Shared Sources", .setSourceEffectDefaults(source.id, effects))
            result[result.count - 1].sourceKind = source.payload.isCamera ? "camera" : source.payload.isScreen ? "screen" : nil
            if result[result.count - 1].sourceKind != nil { result[result.count - 1].sourceAvailable = controllerSourceSelectionError(source) == nil }
            if source.payload.isMedia {
                add("source.\(source.id.rawValue.uuidString).animation.replay", "Replay Shared Media / Animation — \(source.name)", "Animations", .mediaRestart(source.id))
            }
            if let deviceID = controllerReactionDeviceID(source) {
                for reaction in CameraReaction.allCases {
                    add("camera.\(source.id.rawValue.uuidString).reaction.\(reaction.rawValue)", "\(reaction.displayName) — \(source.name)", "Camera Reactions", .triggerCameraReaction(deviceID, reaction))
                }
            }
        }
        for pad in soundboardStore.pads {
            let id = pad.id.rawValue.uuidString
            add("sound.\(id).trigger", "Trigger \(pad.name)", "Sound", .triggerSoundPad(pad.id))
            add("sound.\(id).stop", "Stop \(pad.name)", "Sound", .stopSoundPad(pad.id))
            add("sound.\(id).play", "Play \(pad.name)", "Sound", .playSoundPad(pad.id))
            add("sound.\(id).pause", "Pause \(pad.name)", "Sound", .pauseSoundPad(pad.id))
            add("sound.\(id).restart", "Restart \(pad.name)", "Sound", .restartSoundPad(pad.id))
            add("sound.\(id).loop", "Toggle Loop \(pad.name)", "Sound", .setSoundPadLoop(pad.id, !pad.loops))
            add("sound.\(id).loop.on", "Loop \(pad.name)", "Sound", .setSoundPadLoop(pad.id, true))
            add("sound.\(id).loop.off", "Disable Loop \(pad.name)", "Sound", .setSoundPadLoop(pad.id, false))
            addSoundAudio(prefix: "sound.\(id)", id: pad.id, name: pad.name)
        }
        for playlist in soundboardStore.playlists {
            let id = playlist.id.rawValue.uuidString
            add("playlist.\(id).play", "Play \(playlist.name)", "Sound", .playlistPlay(playlist.id))
            add("playlist.\(id).pause", "Pause \(playlist.name)", "Sound", .playlistPause(playlist.id))
            add("playlist.\(id).stop", "Stop \(playlist.name)", "Sound", .playlistStop(playlist.id))
            add("playlist.\(id).next", "Next Track — \(playlist.name)", "Sound", .playlistNext(playlist.id))
            add("playlist.\(id).previous", "Previous Track — \(playlist.name)", "Sound", .playlistPrevious(playlist.id))
            addSoundAudio(prefix: "playlist.\(id)", id: playlist.id, name: playlist.name)
        }
        if includeMacros {
        for macro in macros.document.macros {
            add("macro.\(macro.id.uuidString).run", "Run \(macro.name)", "Macros", .runMacro(macro.id))
        }
        add("macro.cancel", "Cancel Running Macro", "Macros", .cancelMacro)
        }
        // These are discoverability notices, never assignable fake commands.
        add("comments.previous", "Select Previous Queued Comment", "Comments", .selectPreviousComment)
        add("comments.next", "Select Next Queued Comment", "Comments", .selectNextComment)
        add("comments.showLast", "Show Last Comment", "Comments", .showLastComment)
        add("comments.show", "Show Selected Comment in Preview", "Comments", .showSelectedComment)
        add("comments.hide", "Hide Comment in Preview", "Comments", .hideComment)
        add("interview.lock", "Lock Guest Room", "Guests", .interview(.lock(true)))
        add("interview.unlock", "Unlock Guest Room", "Guests", .interview(.lock(false)))
        add("interview.disconnect", "Disconnect Guest Room", "Guests", .interview(.disconnect))
        add("interview.rejoin", "Rejoin Guest Room", "Guests", .interview(.rejoin))
        add("interview.end", "End Guest Room", "Guests", .interview(.end))
        for guest in state.interview.snapshot.members {
            let prefix = "interview.guest.\(guest.id.uuidString.lowercased())"
            add(prefix + ".admit", "Admit \(guest.name) Backstage", "Guests", .interview(.admit(guest.id)))
            add(prefix + ".onair", "Allow \(guest.name) in Program", "Guests", .interview(.onair(guest.id)))
            add(prefix + ".backstage", "Send \(guest.name) Backstage", "Guests", .interview(.backstage(guest.id)))
            add(prefix + ".monitor.on", "Allow \(guest.name) in Monitor", "Guests", .interview(.monitor(guest.id, true)))
            add(prefix + ".monitor.off", "Remove \(guest.name) from Monitor", "Guests", .interview(.monitor(guest.id, false)))
            add(prefix + ".screen.approve", "Approve \(guest.name)'s Screen", "Guests", .interview(.approveScreen(guest.id, true)))
            add(prefix + ".screen.revoke", "Revoke \(guest.name)'s Screen", "Guests", .interview(.approveScreen(guest.id, false)))
            add(prefix + ".media.reconnect", "Reconnect \(guest.name)'s Media", "Guests", .interview(.restartMedia(guest.id)))
            add(prefix + ".remove", "Remove \(guest.name)", "Guests", .interview(.remove(guest.id)))
            if let context = currentGuestCommandContext(for: guest.id) {
                add(prefix + ".mute", "Mute \(guest.name)", "Guests", .interview(.setMuted(context, true)))
                add(prefix + ".unmute", "Unmute \(guest.name)", "Guests", .interview(.setMuted(context, false)))
                add(prefix + ".solo", "Solo \(guest.name) in Monitor", "Guests", .interview(.setSolo(context, true)))
                add(prefix + ".unsolo", "Clear \(guest.name)'s Monitor Solo", "Guests", .interview(.setSolo(context, false)))
            }
        }
        return result
    }
}

struct StudioCommandPalette: View {
    @ObservedObject var shortcuts: StudioShortcutController
    let actions: [StudioPaletteAction]
    @State private var search = ""
    @State private var selection: String?
    @FocusState private var searchFocused: Bool
    private var matches: [StudioPaletteAction] {
        StudioPaletteValues.matches(actions, search: search)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Command Palette").studioTextStyle(.title2)
                Spacer()
                Button("Shortcuts…") { shortcuts.openEditorAfterPalette = true; shortcuts.palettePresented = false }
                Button("Close") { shortcuts.palettePresented = false }
            }
            TextField("Search studio actions", text: $search)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .onSubmit { run(selection ?? matches.first?.id) }
                .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
            List(selection: $selection) {
                ForEach(matches) { action in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(action.title)
                            Text(action.unavailableReason ?? action.category).studioTextStyle(.caption).foregroundStyle(.studioSecondary)
                        }
                        Spacer()
                        Text(StudioPaletteValues.bindings(shortcuts.document.bindings, commandID: action.id).map { $0.chord.displayName }.joined(separator: " / "))
                            .studioTextStyle(.caption).monospaced()
                        Button("Run") { run(action.id) }.disabled(action.unavailableReason != nil)
                    }
                    .tag(action.id)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("\(action.title), \(action.unavailableReason ?? "available")")
                }
            }
            Text("Return runs the selected action. Escape closes. ↑/↓ navigate results.").studioTextStyle(.caption).foregroundStyle(.studioSecondary)
        }
        .padding(20).frame(minWidth: 460, idealWidth: 580, minHeight: 360, idealHeight: 500)
        .onAppear { searchFocused = true }
        .onChange(of: search) { _, _ in selection = matches.first?.id }
        .onExitCommand { shortcuts.palettePresented = false }
    }
    private func moveSelection(_ offset: Int) {
        guard !matches.isEmpty else { return }
        let current = matches.firstIndex { $0.id == selection } ?? (offset > 0 ? -1 : matches.count)
        selection = matches[min(matches.count - 1, max(0, current + offset))].id
    }
    private func run(_ id: String?) {
        guard let id, let action = actions.first(where: { $0.id == id }), action.unavailableReason == nil else { return }
        shortcuts.palettePresented = false
        shortcuts.execute(id: id)
    }
}

struct StudioShortcutEditor: View {
    @ObservedObject var shortcuts: StudioShortcutController
    let actions: [StudioPaletteAction]
    @State private var search = ""
    private var matches: [StudioPaletteAction] {
        StudioPaletteValues.matches(actions, search: search)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Keyboard Shortcuts").studioTextStyle(.title2)
                Spacer()
                Button("Done") { shortcuts.cancelRecording(); shortcuts.editorPresented = false }
            }
            Toggle("Enable global shortcuts while other apps are active", isOn: Binding(
                get: { shortcuts.document.globalEnabled }, set: { shortcuts.setGlobalEnabled($0) }))
            Text("Each global binding also needs its Global switch enabled and Command + Option or Control. macOS reports shortcuts already owned by another app. Text fields in Stream suppress production shortcuts.")
                .studioTextStyle(.caption).foregroundStyle(.studioSecondary)
            TextField("Search actions", text: $search).textFieldStyle(.roundedBorder)
            if let id = shortcuts.recordingCommandID {
                HStack {
                    Text("Press a shortcut for \(actions.first { $0.id == id }?.title ?? id). Escape cancels.")
                    Button("Cancel") { shortcuts.cancelRecording() }
                }.accessibilityLabel("Recording shortcut. Press keys, or Escape to cancel.")
            }
            if let message = shortcuts.message { Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(matches) { action in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(action.title)
                                Spacer()
                                Button("Add Shortcut") { shortcuts.record(action.id) }.disabled(action.command == nil)
                            }
                            if let reason = action.unavailableReason { Text(reason).studioTextStyle(.caption).foregroundStyle(.studioSecondary) }
                            ForEach(StudioPaletteValues.bindings(shortcuts.document.bindings, commandID: action.id)) { binding in
                                bindingRow(binding)
                            }
                        }
                        Divider()
                    }
                    ForEach(StudioPaletteValues.missingBindings(shortcuts.document.bindings, actions: actions)) { binding in
                        VStack(alignment: .leading) {
                            Text("Missing target — mapping retained").studioTextStyle(.callout)
                            bindingRow(binding)
                        }
                    }
                }
            }
        }
        .padding(20).frame(minWidth: 460, idealWidth: 640, minHeight: 400, idealHeight: 560)
        .onExitCommand { shortcuts.cancelRecording(); shortcuts.editorPresented = false }
        .onDisappear { shortcuts.cancelRecording() }
    }
    private func bindingRow(_ binding: StudioShortcutBinding) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(binding.chord.displayName).studioTextStyle(.body).monospaced()
                Toggle("Global", isOn: Binding(get: { binding.global }, set: { shortcuts.setGlobal(binding, enabled: $0) }))
                    .disabled(!binding.chord.supportsGlobal)
                Spacer()
                Button("Remove") { shortcuts.remove(binding) }
            }
            if let error = shortcuts.globalErrors[binding.commandID] { Text(error).studioTextStyle(.caption).foregroundStyle(.orange) }
        }
    }
}

/// Captures the one studio's NSWindow instead of resolving whichever app
/// window happens to be key when a global shortcut is pressed.
struct StudioShortcutWindowAttachment: NSViewRepresentable {
    let shortcuts: StudioShortcutController
    @Environment(\.openWindow) private var openWindow
    final class Attachment: NSView {
        var attach: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach?(window) }
    }
    func makeNSView(context: Context) -> Attachment {
        let view = Attachment(); view.attach = { attach($0) }; return view
    }
    func updateNSView(_ nsView: Attachment, context: Context) { attach(nsView.window) }
    private func attach(_ window: NSWindow?) {
        shortcuts.install(window: window)
        ExternalDisplayOutputController.attachStudioWindow(window)
        let open = openWindow
        StudioAutomationEndpoint.shared.attachStudioWindow(window, reopen: { open(id: "studio") })
    }
}

/// Keep pure sequence predicates outside SwiftUI's actor-isolated body. Older
/// supported Swift compilers crash while emitting an isolated Bool thunk for
/// nested predicates that implicitly capture the view.
private enum StudioPaletteValues {
    static func matches(_ actions: [StudioPaletteAction], search: String) -> [StudioPaletteAction] {
        actions.filter { search.isEmpty || "\($0.title) \($0.category)".localizedCaseInsensitiveContains(search) }
    }
    static func bindings(_ values: [StudioShortcutBinding], commandID: String) -> [StudioShortcutBinding] {
        values.filter { $0.commandID == commandID }
    }
    static func missingBindings(_ values: [StudioShortcutBinding], actions: [StudioPaletteAction]) -> [StudioShortcutBinding] {
        let ids = Set(actions.map(\.id))
        return values.filter { !ids.contains($0.commandID) }
    }
}
