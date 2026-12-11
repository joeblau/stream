import StreamCore
import SwiftUI

/// A YouTube account page › Stream and Binding: the channel's streams, a new
/// stream, and the review that binds the selected event to one. Emits one
/// form section; its sheets and resets hang on rows that are always present.
struct YouTubeStreamControls: View {
    @ObservedObject var accounts: ProviderAccountSession
    @ObservedObject var pending: ProviderPendingCatalog
    let channelID: String
    let event: ProviderEvent?
    @State private var streamID = ""
    @State private var creating = false
    private var streams: [YouTubeLiveStream] { accounts.youtubeStreams.filter { $0.channelID == channelID } }
    private var snapshot: ProviderAccountSnapshot { accounts.snapshot(.youtube) }
    private var writable: Bool {
        snapshot.scopes.contains("https://www.googleapis.com/auth/youtube") || snapshot.scopes.contains("https://www.googleapis.com/auth/youtube.force-ssl")
    }

    var body: some View {
        SettingsSection("Stream and Binding",
                        footer: "Binding needs a current upcoming event you own and an RTMP stream that is inactive or ready. It sends no video and keeps the event’s automatic start and stop settings. Creating a stream and binding it are separate steps, so if binding fails the new stream is kept for you to repair.") {
            LabeledContent {
                Button("Refresh") { accounts.refreshYouTubeStreams() }
                    .disabled(snapshot.isWorking || !accounts.canRequest(.youtube))
                    .accessibilityLabel("Refresh Owned Streams")
            } label: {
                SettingsRowLabel(title: "Your Streams", subtitle: "Reads the streams this channel owns from YouTube.")
            }
            LabeledContent {
                Button("Create Stream…") { creating = true }
                    .disabled(snapshot.isWorking || !writable || !pending.canCreate || !accounts.canRequest(.youtube))
                    .studioSheet(isPresented: $creating) {
                        YouTubeStreamEditor { draft in accounts.createYouTubeStream(draft, channelID: channelID) }
                    }
            } label: {
                SettingsRowLabel(title: "New Stream", subtitle: "Creates a stream at YouTube. It doesn’t start a broadcast.")
            }
            streamPicker
            if let stream = streams.first(where: { $0.id == streamID }) {
                streamRows(stream)
            }
            if let event {
                bindingRows(event)
            }
            LabeledContent {
                Link("Open", destination: URL(string: "https://studio.youtube.com")!)
                    .accessibilityLabel("Open YouTube Studio for early start or repair")
            } label: {
                SettingsRowLabel(title: "YouTube Studio", subtitle: "For starting an event early, or for repairs.")
            }
        }
    }

    /// Always present, so it also carries the binding review and the resets
    /// that follow a change of channel or event.
    private var streamPicker: some View {
        Picker("Stream", selection: $streamID) {
            Text("Choose a Stream").tag("")
            ForEach(streams) { stream in
                Text("\(stream.title) · \(stream.state.rawValue)").tag(stream.id)
            }
        }
        .studioSheet(isPresented: Binding(get: { accounts.bindingReview != nil }, set: { if !$0 { accounts.clearBindingReview() } })) {
            if let review = accounts.bindingReview {
                YouTubeBindingConfirmation(review: review, canRetain: pending.canRetain([.init(review.event), .init(review.stream)])) { replacing in
                    accounts.bindYouTube(review, replacingExisting: replacing)
                } cancel: { accounts.clearBindingReview() }
            }
        }
        .onChange(of: channelID) { _, _ in streamID = ""; accounts.clearBindingReview() }
        .onChange(of: event?.id) { _, _ in accounts.clearBindingReview() }
    }

    @ViewBuilder
    private func streamRows(_ stream: YouTubeLiveStream) -> some View {
        LabeledContent("Stream ID") {
            Text(stream.id)
                .font(.callout.monospaced())
                .foregroundStyle(.studioSecondary)
                .textSelection(.enabled)
        }
        SettingsValueRow("Ingest Profile",
                         value: "\(stream.ingestionType ?? "unverified") · \(stream.resolution ?? "unverified") · \(stream.frameRate ?? "unverified")")
    }

    @ViewBuilder
    private func bindingRows(_ event: ProviderEvent) -> some View {
        LabeledContent("Event’s Bound Stream") {
            Text(event.boundStreamID ?? "None or unverified")
                .font(.callout.monospaced())
                .foregroundStyle(.studioSecondary)
                .textSelection(.enabled)
        }
        LabeledContent {
            Button("Review Binding…") {
                accounts.reviewYouTubeBinding(eventID: event.id, streamID: streamID, channelID: channelID)
            }
            .disabled(snapshot.isWorking || !writable || streamID.isEmpty || !accounts.canRequest(.youtube))
        } label: {
            SettingsRowLabel(title: "Bind the Event to the Stream", subtitle: "Shows what will change before anything is sent.")
        }
    }
}

/// The sheet that creates a stream at YouTube.
private struct YouTubeStreamEditor: View {
    let save: (YouTubeStreamDraft) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = YouTubeStreamDraft()

    var body: some View {
        SettingsForm {
            SettingsSection("Create YouTube Stream",
                            footer: "The stream uses RTMP. Choose Variable for both resolution and frame rate, or a pair that matches your destination. This sets up the stream at YouTube; it doesn’t start a broadcast or change your encoder settings. YouTube receives one request, and the ID it returns is saved in this project before any binding. If the outcome is unknown, check YouTube Studio before you create the stream again.") {
                TextField("Title", text: $draft.title, prompt: Text("1–128 characters"))
                    .accessibilityLabel("Stream title (1–128 characters)")
                Picker("Resolution", selection: $draft.resolution) {
                    ForEach(YouTubeStreamDraft.Resolution.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Frame Rate", selection: $draft.frameRate) {
                    ForEach(YouTubeStreamDraft.FrameRate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Toggle("Allow Reuse Across Broadcasts", isOn: $draft.reusable)
                    .accessibilityLabel("Allow stream reuse across broadcasts")
            }
            Section {
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                    Button("Create on YouTube") { save(draft); dismiss() }
                        .disabled((try? draft.validate()) == nil)
                }
            }
        }
        .frame(width: 520, height: 460)
    }
}

/// The sheet that shows exactly what a binding will change, and sends it.
private struct YouTubeBindingConfirmation: View {
    let review: YouTubeBindingReview
    let canRetain: Bool
    let save: (Bool) -> Void
    let cancel: () -> Void
    @State private var replace = false

    var body: some View {
        SettingsForm {
            SettingsSection("Review YouTube Binding",
                            footer: "Before the one request is sent, Stream checks again who owns the event, its lifecycle, whether the stream is ready, the existing binding and the automatic settings. Any change makes this review out of date.") {
                identifier("Channel", review.event.channelID ?? "unverified")
                identifier("Event", "\(review.event.title) · \(review.event.id)")
                identifier("Stream", "\(review.stream.title) · \(review.stream.id)")
                identifier("Current Binding", review.event.boundStreamID ?? "none")
                SettingsValueRow("Automatic Start", value: setting(review.event.enableAutoStart))
                SettingsValueRow("Automatic Stop", value: setting(review.event.enableAutoStop))
                warnings
            }
            Section {
                HStack {
                    Spacer()
                    Button("Cancel") { cancel() }
                    Button(review.event.boundStreamID == review.stream.id ? "Verify Existing Binding" : "Bind Reviewed Event") { save(replace) }
                        .disabled(!canRetain || (review.replacesExisting && !replace))
                }
            }
        }
        .frame(width: 560, height: 560)
    }

    @ViewBuilder
    private var warnings: some View {
        if review.replacesExisting {
            Toggle("Replace the Existing Binding", isOn: $replace)
                .accessibilityLabel("Replace the displayed existing stream binding")
            SettingsNotice("This disconnects the event from its previous stream. No separate unbind request is sent.")
        }
        if review.event.enableAutoStart == true {
            SettingsNotice("Automatic start is on at YouTube. Starting to send later may publish this broadcast. Binding keeps that setting.")
        }
        if !canRetain {
            SettingsNotice("This project’s list of repair IDs is full or can’t be saved, so no binding request will be sent.")
        }
    }

    private func identifier(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .font(.callout.monospaced())
                .foregroundStyle(.studioSecondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func setting(_ value: Bool?) -> String {
        value.map { $0 ? "On" : "Off" } ?? "Unknown"
    }
}

/// A service's account page › the last request and the IDs this project
/// keeps for repairs. Emits form sections, and nothing when there is nothing
/// to show.
struct ProviderPendingControls: View {
    @ObservedObject var accounts: ProviderAccountSession
    @ObservedObject var pending: ProviderPendingCatalog

    var body: some View {
        if accounts.lastSchedulingReceipt != nil || pending.error != nil {
            SettingsSection("Last Request") {
                if let receipt = accounts.lastSchedulingReceipt {
                    LabeledContent {
                        Text(label(receipt.state))
                            .foregroundStyle(.studioSecondary)
                            .multilineTextAlignment(.trailing)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(receipt.action)
                            if !receipt.resourceID.isEmpty {
                                Text(receipt.resourceID)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.studioSecondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    if let failure = receipt.failure {
                        SettingsNotice(failure.localizedDescription)
                    }
                }
                if let error = pending.error {
                    SettingsNotice(error)
                }
            }
        }
        if !pending.document.records.isEmpty {
            SettingsSection("Repair IDs",
                            footer: "These IDs are saved copies of public details; what the service holds is unknown until it is read again. Restoring a project never creates, binds, retries or starts anything. Forgetting an ID here leaves the event or stream at the service untouched.") {
                SettingsValueRow("Saved in This Project", value: "\(pending.document.records.count) of 128")
                ForEach(pending.document.records) { record in
                    ProviderPendingRecordRow(record: record, pending: pending)
                }
            }
        }
    }

    private func label(_ state: ProviderSchedulingReceipt.State) -> String {
        switch state {
        case .acknowledged: "Provider acknowledged"
        case .observed: "Fresh provider observation"
        case .blocked: "Not completed"
        case .unconfirmed: "Provider outcome unknown · never replayed"
        }
    }
}

/// One saved repair ID, and the confirmation that precedes forgetting it.
private struct ProviderPendingRecordRow: View {
    let record: ProviderPendingRecord
    @ObservedObject var pending: ProviderPendingCatalog
    @State private var forgetting = false

    var body: some View {
        LabeledContent {
            Button("Forget…", role: .destructive) { forgetting = true }
                .disabled(!pending.writable)
                .accessibilityLabel("Forget Local ID…")
                .confirmationDialog("Forget this local repair ID?", isPresented: $forgetting, titleVisibility: .visible) {
                    Button("Forget \(record.providerID)", role: .destructive) { pending.remove(record.id) }
                } message: {
                    Text("The remote event or stream remains. Copy its ID first if you still need it for repair.")
                }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(record.kind.rawValue.capitalized) · \(record.title)")
                Text("\(record.channelID) · \(record.providerID)")
                    .font(.callout.monospaced())
                    .foregroundStyle(.studioSecondary)
                    .textSelection(.enabled)
            }
        }
    }
}
