import SwiftUI

/// One help topic: a short guide to a part of the studio.
struct StudioHelpTopic: Hashable, Identifiable {
    let title: String
    let systemImage: String
    let tint: Color
    let paragraphs: [String]

    var id: String { title }

    static let all: [StudioHelpTopic] = [
        StudioHelpTopic(title: "One Screen", systemImage: "rectangle.inset.filled", tint: .blue, paragraphs: [
            "The studio shows one screen: Program, what you are sending. Scene selections and layer edits apply to it immediately.",
            "Click a scene to open its layers beside the screen; Properties, at the top of the layers, opens the scene and selected-layer settings. Go Live and Record are at the top of the window.",
            "Annotation tools, colors and visibility are in the Annotate menu. Start and stop preview, recording, and live output independently."
        ]),
        StudioHelpTopic(title: "Audio Routing", systemImage: "waveform", tint: .orange, paragraphs: [
            "Program is the outgoing mix. Monitor is headphone playback; use headphones to avoid feedback.",
            "Per-channel mute, gain, routing, effects, and delay affect the corresponding bus.",
            "A guest's return needs mix-minus so they do not hear their own voice."
        ]),
        StudioHelpTopic(title: "Sources and Permissions", systemImage: "video.fill", tint: .blue, paragraphs: [
            "Choose cameras that macOS exposes, screen selections, media, PDFs, Syphon servers or web overlays in Settings › Sources.",
            "Grant camera/microphone access and choose screen content through the system picker. Repair missing identities or revoked permissions before production.",
            "NDI, DeckLink and Zoom require separate qualified adapters; selecting a source does not supply one."
        ]),
        StudioHelpTopic(title: "Interview Guests", systemImage: "person.2.fill", tint: .green, paragraphs: [
            "In Settings › Guests, connect your configured interview service and copy a private expiring invite for your guest. Prepare saved camera/screen slots and layouts before admission.",
            "Admit one guest Backstage and add their layout to the scene; it reaches Program immediately. On Air separately permits the guest's media in Program. Screen sharing needs separate approval.",
            "Allow in Monitor enables private listening; Solo in Monitor grants no Program permission. Public show audio return excludes the guest's own voice.",
            "Choose Program, Secondary or Clean as the Video Source, then start Video Return to share that feed when resources allow. Clean omits project overlays and live annotations while retaining scene layers. Stop and privacy slate disable video. Reconnect resets the source to Program; sharing always needs a new Start.",
            "Share Future Public Chat explicitly sends new public studio messages to a separate guest panel, with clipping and omission limits. Sharing starts off and reconnect clears it. Private messages stay in the guest conversation.",
            "Hold to Talk Privately uses the running primary microphone and silences its public, monitoring and isolated routes while held. Release or safety cancellation restores those routes, so continuing speech may be public.",
            "Rejoin and media reconnection require deliberate action."
        ]),
        StudioHelpTopic(title: "Outputs and Rehearsal", systemImage: "dot.radiowaves.left.and.right", tint: .red, paragraphs: [
            "Configure destinations in Settings › Destinations. LIVE requires a publisher acknowledgment; Connecting and Reconnecting have distinct states.",
            "Local rehearsal uses preview and recording. Provider private/test broadcasts require provider support.",
            "Recording errors are shown independently of network output."
        ]),
        StudioHelpTopic(title: "Schedule a Show", systemImage: "calendar", tint: .red, paragraphs: [
            "In Settings › Destinations › Destination Options › Accounts and Events, open a service and choose Schedule Show, then enter event details and select destinations.",
            "Supported owned YouTube channels receive one creation per plan. Existing event IDs require review; conflicting selections are blocked. Other providers require external scheduling.",
            "Results remain independent; an unconfirmed request may have succeeded, so refresh the provider before creating another plan.",
            "Scheduling does not bind ingest or start output. Thumbnail upload and event edits remain explicit provider controls."
        ]),
        StudioHelpTopic(title: "Chat and Comment Queue", systemImage: "bubble.left.and.bubble.right.fill", tint: .green, paragraphs: [
            "Use Restream in Settings › Comments or explicitly Read Public Chat for an authorized YouTube/Twitch account.",
            "Search/filter public messages, favorite them and build a queue. The pin beside a name puts that message over Program, in the bottom-right corner, and takes it off again immediately.",
            "Long comments use complete pages: Previous/Next Page stages each page. Avatar is off by default and loads only available supported public images.",
            "Reply/delete require the actual provider's granted permissions; threaded YouTube replies are unavailable.",
            "Static Twitch emote tiles are off by default; explicitly enable them, then stage a supported tile; it reaches Program immediately. Animated and inline image emotes remain unavailable.",
            "Viewer readings can be unavailable or stale; ingest alone never proves remote audience state."
        ]),
        StudioHelpTopic(title: "Audience Events", systemImage: "sparkles", tint: .green, paragraphs: [
            "Filter supported public event types and choose text-card palettes in Audience Events. Manual Alert Promotion starts off.",
            "Create or select a separate alert slot, then Stage Alert to put it on Program. Hide and page changes apply immediately.",
            "Event arrival never changes Program.",
            "Supported static Twitch emote tiles require explicit enablement and Stage Alert. Graphical stickers, animated emotes and reaction feeds remain unavailable."
        ]),
        StudioHelpTopic(title: "Secondary Canvas", systemImage: "rectangle.split.2x1.fill", tint: .indigo, paragraphs: [
            "Open Settings › Outputs › Secondary Canvas. Copy Program Geometry, choose the secondary size, then drag or change visibility in Secondary Preview.",
            "Follow Program restores a layer's geometry link. Both layouts publish as you edit. Guides remain editor-only.",
            "Select Program or Secondary layout in each destination. Secondary recording has its own controls and mixed Program audio; encoder reservations and Mac qualification can block a start."
        ]),
        StudioHelpTopic(title: "Recording and Library", systemImage: "record.circle", tint: .red, paragraphs: [
            "The inspector's Video tab selects MP4/MOV, H.264/HEVC, quality, folder and file naming, with optional recording on Go Live, a countdown and splitting.",
            "Pause/Resume and New File, at the top of the Video tab, leave streaming active. The Audio tab records available channel/bus taps to isolated WAV/M4A before or after inserts.",
            "Admitted guest camera/screen sources support separate recordings; Backstage or revoked media stays private. Independent widget audio remains unavailable.",
            "Open the inspector's Library tab to inspect sessions, tracks and failures, add markers, preview or trim a new clip, reveal in Finder, share or choose an editor explicitly.",
            "Recording has its own encoder, including when compatible publishing destinations opt into fixed H.264/AAC sharing."
        ]),
        StudioHelpTopic(title: "Stop Local and End Remote", systemImage: "stop.circle.fill", tint: .red, paragraphs: [
            "In Settings › Destinations, Stop Local detaches publishing without a provider completion request.",
            "End Remote freshly verifies and completes a permitted YouTube live event while local delivery continues.",
            "End Both/End All keeps independent results; other connectors need manual remote controls. Recording continues. A lost response stays unknown until review.",
            "An optional saved outro/black scene uses Select Scene; changing Program or an output session cancels its delayed ending."
        ]),
        StudioHelpTopic(title: "Optional Device Outputs", systemImage: "web.camera.fill", tint: .green, paragraphs: [
            "Settings › Outputs offers the virtual camera and clean external display feed; the microphone's install instructions are separate.",
            "A virtual device requires explicit enablement and its signed installation/OS activation path. Receiving-app and physical-device compatibility remain unqualified.",
            "Optional adapter registrations start disabled and require explicit pairing; a declared media capability is not an installed transport."
        ]),
        StudioHelpTopic(title: "Stream Deck Pairing", systemImage: "square.grid.3x3.fill", tint: .gray, paragraphs: [
            "Choose Stream › Reinstall Stream Deck Plugin… to open the bundled installer in Elgato Stream Deck. Open Stream and the plugin connects automatically; there are no credentials to copy.",
            "Drag fixed actions such as Next Scene or Show Last Comment onto keys, or choose a scene for Run Scene.",
            "Turn off Connect Stream Deck automatically in Settings › Controllers to disconnect and revoke access.",
            "Signed installation, physical devices and Plus hardware still need qualification; the repository Stream Deck guide has build and connection steps."
        ]),
        StudioHelpTopic(title: "External Controls", systemImage: "keyboard.fill", tint: .gray, paragraphs: [
            "The command palette and configurable shortcuts use the same commands as the studio. Global shortcuts require explicit consent.",
            "Hardware and local clients must pair through an enabled authenticated control interface; revoke clients when access is no longer needed.",
            "Actions reject missing or unavailable targets."
        ])
    ]
}

/// Help as a list of topics; each opens its own page.
struct StudioHelpView: View {
    var body: some View {
        SettingsForm {
            SettingsPaneHeader(.help)
            Section {
                ForEach(StudioHelpTopic.all) { topic in
                    SettingsLink(topic.title, systemImage: topic.systemImage, tint: topic.tint, value: topic)
                }
            }
        }
        .navigationDestination(for: StudioHelpTopic.self) { topic in
            StudioHelpTopicPage(topic: topic).settingsPage(topic.title)
        }
    }
}

/// A topic's text at a reading measure.
private struct StudioHelpTopicPage: View {
    let topic: StudioHelpTopic

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    SettingsIconTile(systemImage: topic.systemImage, tint: topic.tint, size: 36)
                    Text(topic.title)
                        .studioTextStyle(.title, weight: .bold)
                        .accessibilityAddTraits(.isHeader)
                }
                .padding(.bottom, 4)
                ForEach(topic.paragraphs, id: \.self) { paragraph in
                    Text(paragraph)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .settingsReadableWidth(660)
        }
    }
}
