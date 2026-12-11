import AppKit
import ImageIO
import StreamCore
import SwiftUI
import UniformTypeIdentifiers

private struct ProviderAccountsKey: EnvironmentKey {
    static let defaultValue: ProviderAccountSession? = nil
}
extension EnvironmentValues {
    var providerAccounts: ProviderAccountSession? {
        get { self[ProviderAccountsKey.self] }
        set { self[ProviderAccountsKey.self] = newValue }
    }
}

/// A service's account page (Destinations › Accounts and Events › a service,
/// and Comments › Connect a service): sign in, pick the channel and event,
/// the service's own tools, the show schedule, repair IDs and public chat.
///
/// The view is the whole page: it owns the form, so its resets, pushed pages
/// and confirmations belong to the page rather than to a row. The host only
/// supplies the title.
struct ProviderAccountsView: View {
    @ObservedObject var accounts: ProviderAccountSession
    @ObservedObject var destinations: DestinationSession
    @ObservedObject private var scheduling: ProviderShowSchedulingCoordinator
    @ObservedObject private var pending: ProviderPendingCatalog
    private let fixedProvider: ManagedProvider?
    private let navigationPath: Binding<NavigationPath>?
    private enum AccountPage: Hashable {
        case schedule, event(EventEditorSelection)

        var title: String {
            switch self {
            case .schedule: return "Schedule Show"
            case .event(let selection):
                return selection.event == nil ? "Create YouTube Event" : "Edit Upcoming YouTube Event"
            }
        }
    }

    init(accounts: ProviderAccountSession, destinations: DestinationSession, provider: ManagedProvider? = nil, chatProvider: ManagedProvider? = nil,
         navigationPath: Binding<NavigationPath>? = nil) {
        self.navigationPath = navigationPath
        fixedProvider = provider ?? chatProvider
        _provider = State(initialValue: fixedProvider ?? .youtube)
        _readChat = State(initialValue: chatProvider == .twitch)
        self.accounts = accounts; self.destinations = destinations; self.pending = accounts.pending; self.scheduling = accounts.showScheduling
    }
    @State private var showSchedule = false
    @State private var provider = ManagedProvider.youtube
    @State private var clientID = ""
    @State private var channelID = ""
    @State private var eventID = ""
    @State private var twitchEndpoint = ""
    @State private var twitchIngestID: Int? = nil
    @StateObject private var twitchIngest = TwitchIngestDiscovery()
    @State private var twitchTitle = ""
    @State private var edit: EventEditorSelection?
    @State private var deleteEvent: ProviderEvent?
    @State private var importJob: Task<Void, Never>?
    @State private var importError: String?
    @State private var importing = false
    @State private var importID = UUID()
    @State private var thumbnail: ThumbnailSelection?
    @State private var readChat = false
    @State private var writeChat = false
    @State private var moderateChat = false
    @State private var banChat = false
    private func openAccountPage(_ page: AccountPage) {
        if let navigationPath { navigationPath.wrappedValue.append(page); return }
        switch page {
        case .schedule: showSchedule = true
        case .event(let selection): edit = selection
        }
    }

    @ViewBuilder private func accountPage(_ page: AccountPage) -> some View {
        switch page {
        case .schedule: ProviderShowSchedulingEditor(coordinator: scheduling, destinations: destinations.draft)
        case .event(let selection):
            YouTubeEventEditor(selection: selection) { draft in
                if let event = selection.event { accounts.editYouTube(eventID: event.id, draft: draft) }
                else { accounts.createYouTube(draft, channelID: channelID) }
            }
        }
    }

    /// In the settings window the schedule and event editors are pushed
    /// pages. A host without a navigation stack gets them as sheets, which
    /// have no title bar, so the sheet carries the title itself.
    private struct AccountNavigation<PageView: View>: ViewModifier {
        let navigationPath: Binding<NavigationPath>?
        @Binding var showSchedule: Bool
        @Binding var edit: EventEditorSelection?
        let page: (AccountPage) -> PageView
        func body(content: Content) -> some View {
            if navigationPath != nil {
                content.navigationDestination(for: AccountPage.self) { destination in
                    page(destination).settingsPage(destination.title)
                }
            } else {
                content.studioSheet(isPresented: $showSchedule) { titled(.schedule) }
                    .studioSheet(item: $edit) { titled(.event($0)) }
            }
        }
        private func titled(_ destination: AccountPage) -> some View {
            VStack(spacing: 0) {
                Text(destination.title)
                    .studioTextStyle(.title2, weight: .bold)
                    .padding(.top, 16)
                page(destination)
            }
            .frame(width: 580, height: 640)
        }
    }

    private static var keychainNote: String {
        "Each service has one account on this Mac, which every project uses. Reauthorizing can choose a different YouTube channel. A project saves which channel and event a destination uses; client IDs, sign-ins and stream keys stay in the Keychain. Account authorization does not start reading comments automatically; connect and manage public comment readers in Settings › Comments."
    }

    private var snapshot: ProviderAccountSnapshot { accounts.snapshot(provider) }
    private var channel: ProviderChannel? { snapshot.channels.first { $0.id == channelID } }
    private var event: ProviderEvent? { snapshot.events.first { $0.id == eventID } }
    private var canManageYouTube: Bool { snapshot.scopes.contains("https://www.googleapis.com/auth/youtube") || snapshot.scopes.contains("https://www.googleapis.com/auth/youtube.force-ssl") }
    private var scheduledEventWriteAvailable: Bool {
        let snapshot = accounts.snapshot(.youtube)
        return !snapshot.isWorking && snapshot.verifiedAt != nil && accounts.canRequest(.youtube) &&
            snapshot.scopes.contains { ["https://www.googleapis.com/auth/youtube", "https://www.googleapis.com/auth/youtube.force-ssl"].contains($0) }
    }
    private var selectedEvents: [ProviderEvent] { snapshot.events.filter { $0.channelID == nil || $0.channelID == channelID } }
    private var isManualOnly: Bool { [.facebookPages, .linkedinLive].contains(provider) }

    var body: some View {
        SettingsForm {
            if fixedProvider == nil {
                servicePicker
            }
            if isManualOnly {
                manualSection
            } else {
                signInSection
                accountSection
                if !snapshot.channels.isEmpty {
                    channelSection
                    serviceSections
                }
                if let importError {
                    Section {
                        SettingsNotice(importError)
                    }
                }
            }
            showScheduleSection
            ProviderPendingControls(accounts: accounts, pending: accounts.pending)
            if let manager = accounts.directChat {
                DirectChatControls(manager: manager)
            }
        }
        .onAppear { clientID = snapshot.clientID }
        .onChange(of: snapshot.clientID) { _, value in if clientID.isEmpty { clientID = value } }
        .onChange(of: provider) { _, _ in twitchIngest.cancel(); twitchIngestID = nil; twitchEndpoint = ""; importJob?.cancel(); importing = false; thumbnail = nil; clientID = snapshot.clientID; channelID = ""; eventID = ""; importError = nil }
        .onChange(of: channelID) { _, _ in twitchIngest.cancel(); twitchIngestID = nil; twitchEndpoint = ""; importJob?.cancel(); importing = false; eventID = ""; thumbnail = nil }
        .onChange(of: eventID) { _, _ in thumbnail = nil }
        .onDisappear { twitchIngest.cancel(); importJob?.cancel(); importJob = nil }
        .modifier(AccountNavigation(navigationPath: navigationPath, showSchedule: $showSchedule, edit: $edit,
                                    page: accountPage))
        .confirmationDialog("Upload thumbnail to YouTube?", isPresented: Binding(get: { thumbnail != nil }, set: { if !$0 { thumbnail = nil } }), titleVisibility: .visible) {
            if let thumbnail {
                Button("Upload to \(thumbnail.title)") {
                    accounts.uploadYouTubeThumbnail(eventID: thumbnail.eventID, channelID: thumbnail.channelID, image: thumbnail.image, mimeType: thumbnail.mimeType)
                    self.thumbnail = nil
                }
            }
        } message: { Text("This sends the selected image to the remote event. Other event settings and local outputs continue.") }
        .confirmationDialog("Delete this upcoming YouTube event?", isPresented: Binding(get: { deleteEvent != nil }, set: { if !$0 { deleteEvent = nil } }), titleVisibility: .visible) {
            if let event = deleteEvent { Button("Delete \(event.title)", role: .destructive) { accounts.deleteYouTube(eventID: event.id); eventID = ""; deleteEvent = nil } }
        } message: { Text("This deletes the selected remote event. Local recording and other destinations continue.") }
    }

    // MARK: - Service

    /// Shown only when the host didn't open the page for one service.
    private var servicePicker: some View {
        Section {
            Picker("Service", selection: $provider) {
                ForEach(ManagedProvider.allCases) { Text($0.name).tag($0) }
            }
            .accessibilityLabel("Provider account")
        }
    }

    private var helpRow: some View {
        LabeledContent {
            Link("Open", destination: provider.repairURL)
                .accessibilityLabel("Account / access repair")
        } label: {
            SettingsRowLabel(title: "Account and Access Help",
                             subtitle: "Opens \(provider.name)’s page for setting up or repairing access.")
        }
    }

    // MARK: - Services Stream can't sign in to

    private var manualSection: some View {
        SettingsSection("Account", footer: provider.accountGate + " " + Self.keychainNote) {
            SettingsNotice("Stream can’t sign in to \(provider.name), so its account, scheduling, chat and event controls aren’t available here. Add a custom RTMPS destination with the server and stream key your eligible account issues.",
                           kind: .info)
            LabeledContent {
                Button("Add Destination") { destinations.createManual(provider) }
                    .accessibilityLabel("Add Manual RTMPS Draft")
            } label: {
                SettingsRowLabel(title: "Manual RTMPS Destination",
                                 subtitle: "Adds a destination that is off. Finish it under Your Destinations.")
            }
            helpRow
        }
    }

    // MARK: - Sign in

    private var signInSection: some View {
        SettingsSection("Sign In", footer: signInFooter) {
            if provider == .restream {
                SettingsNotice("Connect your own Restream app or configured authorization service in Settings › Comments › Restream, then refresh here. Stream doesn’t include a Restream application secret.",
                               kind: .info)
                SettingsRowLabel(title: "Authorization", subtitle: authorizationStatus)
            } else {
                TextField("Client ID", text: $clientID,
                          prompt: Text(provider == .youtube ? "Google Desktop client ID" : "Twitch public application client ID"))
                    .autocorrectionDisabled()
                    .accessibilityLabel(provider == .youtube ? "Google Desktop client ID" : "Twitch public application client ID")
                if provider == .twitch {
                    twitchPermissionToggles
                }
                LabeledContent {
                    Button(snapshot.hasCredential ? "Reauthorize Account…" : "Connect Account…") { authorize() }
                        .disabled(clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || snapshot.isWorking)
                } label: {
                    SettingsRowLabel(title: "Authorization", subtitle: authorizationStatus)
                }
            }
            progressRows
            if let failure = snapshot.localCredentialFailure {
                SettingsNotice(failure)
            } else if let failure = snapshot.failure {
                SettingsNotice(failure.localizedDescription)
            }
            if let until = snapshot.retryUntil {
                SettingsNotice("The service asked Stream to wait until \(until.formatted(date: .omitted, time: .standard)).",
                               kind: .info)
            }
        }
    }

    private var signInFooter: String {
        var text = provider.accountGate
        if provider == .twitch {
            text += " The optional chat permissions apply only after Twitch grants them when you reauthorize; what is already granted is listed under Account."
        }
        return text + " Cancelling a request only stops Stream from waiting; it can’t undo a change the service already made. Refresh before you retry after an unclear reply."
    }

    private var authorizationStatus: String {
        guard snapshot.hasCredential else { return "Not connected." }
        guard let date = snapshot.verifiedAt else {
            return "Authorization saved. Access hasn’t been checked on this page yet."
        }
        return "Authorization saved. Access checked at \(date.formatted(date: .omitted, time: .standard))."
    }

    /// Twitch grants each chat permission separately; these choose which
    /// ones the next authorization asks for.
    @ViewBuilder
    private var twitchPermissionToggles: some View {
        Toggle("Request Public Chat Reading", isOn: $readChat)
        Toggle("Request Public Chat Posting", isOn: $writeChat)
        Toggle("Request Targeted Chat Deletion", isOn: $moderateChat)
        Toggle("Request Chat Timeouts and Bans", isOn: $banChat)
    }

    private func authorize() {
        let scopes = provider == .twitch ? [(readChat, "user:read:chat"), (writeChat, "user:write:chat"), (moderateChat, "moderator:manage:chat_messages"), (banChat, "moderator:manage:banned_users")].compactMap { $0.0 ? $0.1 : nil } : []
        accounts.authorize(provider, clientID: clientID, additionalScopes: scopes)
    }

    /// A request in flight, and the code Twitch asks you to enter.
    @ViewBuilder
    private var progressRows: some View {
        if snapshot.isWorking {
            LabeledContent {
                Button("Cancel") { accounts.cancel(provider) }
            } label: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(snapshot.action)
                }
            }
        }
        if let prompt = snapshot.devicePrompt {
            LabeledContent {
                Link("Open Twitch", destination: prompt.verificationURL)
                    .accessibilityLabel("Open Twitch authorization")
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Twitch Device Code")
                    Text(prompt.userCode)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    Text("Code expires \(prompt.expiresAt.formatted(date: .omitted, time: .shortened)).")
                        .studioTextStyle(.callout)
                        .foregroundStyle(.studioSecondary)
                }
            }
        }
    }

    // MARK: - Account

    private var accountSection: some View {
        SettingsSection("Account", footer: Self.keychainNote) {
            LabeledContent {
                Button("Refresh") { accounts.refresh(provider) }
                    .disabled(snapshot.isWorking || !accounts.canRequest(provider))
                    .accessibilityLabel("Refresh Channels / Events")
            } label: {
                SettingsRowLabel(title: "Channels and Events", subtitle: refreshStatus)
            }
            if snapshot.hasCredential && provider != .restream {
                SettingsRowLabel(title: "Granted Permissions",
                                 subtitle: snapshot.scopes.isEmpty
                                     ? "Not available, so controls that change things at the service stay off."
                                     : snapshot.scopes.joined(separator: ", "))
            }
            helpRow
            HStack {
                Spacer()
                Button("Forget Authorization", role: .destructive) { accounts.forget(provider) }
                    .disabled(snapshot.isWorking)
            }
        }
    }

    private var refreshStatus: String {
        guard let date = snapshot.verifiedAt else { return "Not checked yet." }
        return "Checked at \(date.formatted(date: .omitted, time: .standard)). The service can change at any time; refresh before you act."
    }

    // MARK: - Channel and event

    private var channelSection: some View {
        SettingsSection(provider == .twitch ? "Channel" : "Channel and Event") {
            Picker("Channel", selection: $channelID) {
                Text("Choose a Channel").tag("")
                ForEach(snapshot.channels) { Text($0.title).tag($0.id) }
            }
            .accessibilityLabel("Authorized channel")
            if provider == .youtube || provider == .restream {
                Picker("Event", selection: $eventID) {
                    Text("Choose an Event").tag("")
                    ForEach(selectedEvents) { Text("\($0.title) · \(snapshot.verifiedAt == nil ? "saved copy, not checked" : $0.state.rawValue)").tag($0.id) }
                }
                .accessibilityLabel("Provider event")
                if let event {
                    eventRows(event)
                }
            }
        }
    }

    @ViewBuilder
    private func eventRows(_ event: ProviderEvent) -> some View {
        LabeledContent("Event ID") {
            Text(event.id)
                .font(.callout.monospaced())
                .foregroundStyle(.studioSecondary)
                .textSelection(.enabled)
        }
        if let date = event.scheduledAt {
            SettingsValueRow("Scheduled", value: "\(date.formatted()) · \(TimeZone.current.identifier)")
        }
        if let url = event.publicURL {
            LabeledContent("Broadcast Page") {
                Link("Open", destination: url)
                    .accessibilityLabel("Open broadcast")
            }
        }
        if let url = event.coverURL {
            LabeledContent("Public Event Cover") {
                Link("Open", destination: url)
                    .accessibilityLabel("Open public event cover")
            }
        }
        if provider == .restream, !event.description.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Description")
                Text(event.description)
                    .studioTextStyle(.callout)
                    .foregroundStyle(.studioSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        if provider == .youtube {
            LabeledContent {
                Text((event.latencyPreference ?? .unknown).label)
                    .foregroundStyle(.studioSecondary)
            } label: {
                SettingsRowLabel(title: "Latency Preference",
                                 subtitle: "YouTube’s setting, not a measurement of delivery delay.")
            }
        }
    }

    @ViewBuilder
    private var serviceSections: some View {
        switch provider {
        case .youtube: youtubeSections
        case .twitch: twitchSections
        case .restream: restreamSection
        default: EmptyView()
        }
    }

    // MARK: - YouTube

    @ViewBuilder
    private var youtubeSections: some View {
        youtubeEventSection
        if let event {
            thumbnailSection(event)
        }
        if let channel {
            YouTubeStreamControls(accounts: accounts, pending: accounts.pending, channelID: channel.id, event: event)
        }
        youtubeDestinationSection
    }

    private var youtubeEventSection: some View {
        let unavailable = snapshot.isWorking || snapshot.verifiedAt == nil || channel == nil || !canManageYouTube || !accounts.canRequest(.youtube)
        return SettingsSection("Manage Events",
                               footer: "New events start private, with automatic start and stop off. On an upcoming event you can change the privacy, or upload a JPEG or PNG thumbnail of up to 2 MiB. To start an event early, use YouTube Studio.") {
            SettingsDrillInRow("Create YouTube Event") { openAccountPage(.event(.init(event: nil))) }
                .disabled(unavailable || !pending.canCreate)
            if let event, event.state == .upcoming {
                upcomingEventRows(event, unavailable: unavailable)
            }
            if let receipt = accounts.lastThumbnailReceipt, receipt.eventID == eventID {
                SettingsNotice("YouTube acknowledged the thumbnail upload at \(receipt.time.formatted(date: .omitted, time: .standard)).",
                               kind: .success)
            }
            if let event, let channel {
                LabeledContent {
                    Button("Verify") { accounts.refreshLive(.init(provider: .youtube, channelID: channel.id, eventID: event.id)) }
                        .disabled(snapshot.isWorking || !accounts.canRequest(.youtube))
                        .accessibilityLabel("Verify Selected Event")
                } label: {
                    SettingsRowLabel(title: "Selected Event", subtitle: "Reads the event’s current state from YouTube.")
                }
            }
        }
    }

    @ViewBuilder
    private func upcomingEventRows(_ event: ProviderEvent, unavailable: Bool) -> some View {
        SettingsDrillInRow("Edit Event") { openAccountPage(.event(.init(event: event))) }
            .disabled(unavailable)
        LabeledContent {
            Button("Choose…") { chooseThumbnail(event) }
                .disabled(unavailable)
                .accessibilityLabel("Choose Thumbnail…")
        } label: {
            SettingsRowLabel(title: "Thumbnail", subtitle: "Asks before anything is uploaded.")
        }
        LabeledContent {
            Button("Delete…", role: .destructive) { deleteEvent = event }
                .disabled(unavailable)
        } label: {
            SettingsRowLabel(title: "Delete Event", subtitle: "Deletes the upcoming event at YouTube.")
        }
    }

    private func thumbnailSection(_ event: ProviderEvent) -> some View {
        SettingsSection("Public Thumbnails",
                        footer: "Opens YouTube’s public image in your browser. Stream doesn’t download or save the images.") {
            if let thumbnails = event.thumbnails, !thumbnails.isEmpty {
                ForEach(thumbnails) { thumbnail in
                    LabeledContent {
                        Link("Open", destination: thumbnail.url)
                            .accessibilityLabel("Open \(thumbnail.size.rawValue.capitalized) thumbnail")
                    } label: {
                        SettingsRowLabel(title: thumbnail.size.rawValue.capitalized, subtitle: dimensions(of: thumbnail))
                    }
                }
            } else {
                SettingsEmptyRow("No public thumbnails are available.")
            }
        }
    }

    private func dimensions(of thumbnail: YouTubeThumbnail) -> String {
        guard let width = thumbnail.width, let height = thumbnail.height else { return "Dimensions unavailable." }
        return "\(width) × \(height)"
    }

    private var youtubeDestinationSection: some View {
        SettingsSection("Destination",
                        footer: "Create or choose a stream and review its binding first. The destination is added turned off. If the event has automatic start on at YouTube, starting to send can publish it, so review the event’s settings at YouTube.") {
            LabeledContent {
                Button(importing ? "Importing…" : "Add Destination") { importDestination() }
                    .disabled(importing || snapshot.isWorking || snapshot.verifiedAt == nil || channel == nil || event == nil || event?.state == .ended)
                    .accessibilityLabel(importing ? "Importing…" : "Add Bound Event Ingest Draft")
            } label: {
                SettingsRowLabel(title: "Selected Event’s Ingest",
                                 subtitle: "Adds the server and stream key of the event’s bound stream as a new destination.")
            }
        }
    }

    // MARK: - Twitch

    @ViewBuilder
    private var twitchSections: some View {
        SettingsSection("Ingest Server",
                        footer: "Twitch’s server list is public; Stream doesn’t measure latency or availability. Choose a server from the list, or enter the one Twitch shows in your broadcaster settings. Adding the destination needs the permission to read your stream key. The destination is added turned off.") {
            twitchDiscoveryRow
            if !twitchIngest.endpoints.isEmpty {
                Picker("Server", selection: $twitchIngestID) {
                    Text("Choose a Server").tag(nil as Int?)
                    ForEach(twitchIngest.endpoints) { Text($0.name).tag(Optional($0.id)) }
                }
                .disabled(importing)
                .accessibilityLabel("Returned Twitch ingest")
                .onChange(of: twitchIngestID) { _, id in
                    if let id, let endpoint = twitchIngest.endpoint(id: id, for: "twitch:\(channelID)") { twitchEndpoint = endpoint }
                }
            }
            if let failure = twitchIngest.failure {
                SettingsNotice(failure.localizedDescription)
            }
            if let until = twitchIngest.retryUntil {
                SettingsNotice("You can look for servers again at \(until.formatted(date: .omitted, time: .standard)).",
                               kind: .info)
            }
            TextField("Server URL", text: $twitchEndpoint, prompt: Text("From your Twitch broadcaster settings"))
                .disabled(importing)
                .accessibilityLabel("Twitch ingest endpoint from your broadcaster settings")
                .onChange(of: twitchEndpoint) { _, value in
                    if let id = twitchIngestID, twitchIngest.endpoints.first(where: { $0.id == id })?.endpoint != value { twitchIngestID = nil }
                }
            LabeledContent {
                Button(importing ? "Importing…" : "Add Destination") { importDestination() }
                    .disabled(importing || snapshot.isWorking || snapshot.verifiedAt == nil || channel == nil || twitchEndpoint.isEmpty || !snapshot.scopes.contains("channel:read:stream_key"))
                    .accessibilityLabel(importing ? "Importing…" : "Add Twitch Ingest Draft")
            } label: {
                SettingsRowLabel(title: "Twitch Destination",
                                 subtitle: "Adds this server and your channel’s stream key as a new destination.")
            }
        }
        SettingsSection("Channel Title",
                        footer: "Changing the title needs the permission to manage your broadcast. Twitch channel schedules aren’t live events, so Stream can’t schedule or end anything at Twitch; disconnecting only stops sending from this Mac. None of these permissions connects Twitch chat.") {
            TextField("Title", text: $twitchTitle)
                .accessibilityLabel("Twitch channel title")
            HStack {
                Spacer()
                Button("Update Channel Title") {
                    if let channel { accounts.setTwitchTitle(channelID: channel.id, title: twitchTitle) }
                }
                .disabled(snapshot.isWorking || channel == nil || twitchTitle.isEmpty || !snapshot.scopes.contains("channel:manage:broadcast"))
            }
        }
    }

    @ViewBuilder
    private var twitchDiscoveryRow: some View {
        if twitchIngest.isWorking {
            LabeledContent {
                Button("Cancel") { twitchIngest.cancel() }
                    .accessibilityLabel("Cancel Discovery")
            } label: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finding Twitch servers…")
                }
            }
        } else {
            LabeledContent {
                Button("Find Servers") {
                    twitchIngestID = nil
                    twitchIngest.load(for: "twitch:\(channelID)")
                }
                .disabled(importing || twitchIngest.retryUntil != nil)
                .accessibilityLabel("Discover Twitch Ingest Servers")
            } label: {
                SettingsRowLabel(title: "Twitch Servers", subtitle: "Reads Twitch’s public list of ingest servers.")
            }
        }
    }

    // MARK: - Restream

    private var restreamSection: some View {
        SettingsSection("Relay Destination",
                        footer: "This doesn’t attach the selected event or choose downstream channels. Create, edit, attach, delete and end events at Restream; Stream can’t see what happens downstream or guarantee that every platform accepts scheduling. Restream must grant channels.read and stream.read. An older authorization without recorded permissions needs Forget Authorization, then connecting again in Settings › Comments › Restream. Review the relay and the destination’s profile before you turn it on. SRT and RTMPS aren’t available here.") {
            LabeledContent {
                Button(importing ? "Finding Relay…" : "Add Destination") { importDestination() }
                    .disabled(importing || snapshot.isWorking || snapshot.verifiedAt == nil || channel == nil || !accounts.canRequest(.restream))
                    .accessibilityLabel(importing ? "Discovering relay ingest…" : "Add Account Relay Ingest Draft")
            } label: {
                SettingsRowLabel(title: "Restream Relay",
                                 subtitle: "Adds the account’s current RTMP relay and key as a new destination that is off.")
            }
        }
    }

    // MARK: - Show schedule

    private var showScheduleSection: some View {
        SettingsSection("Show Schedule", footer: showScheduleFooter) {
            SettingsDrillInRow("Schedule Show") { openAccountPage(.schedule) }
                .disabled(!scheduling.targets.isEmpty || destinations.draft.isEmpty)
            if scheduling.running {
                LabeledContent {
                    Button("Cancel") { scheduling.cancel() }
                        .accessibilityLabel("Cancel Scheduling")
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Scheduling…")
                    }
                }
            }
            if !scheduling.targets.isEmpty {
                LabeledContent {
                    if !scheduling.running {
                        Button("New Show Plan") { scheduling.newPlan() }
                    }
                } label: {
                    SettingsRowLabel(title: scheduling.title,
                                     subtitle: "\(scheduling.scheduledAt?.formatted(.iso8601) ?? "") · \(scheduling.timezone)")
                }
                ForEach(scheduling.targets) { target in
                    scheduleRows(target)
                }
            }
        }
    }

    private var showScheduleFooter: String {
        if !scheduling.targets.isEmpty {
            return "A new plan can create another event. Review unconfirmed operations at the service first. A show plan doesn’t change which account a destination uses, and it doesn’t start any output."
        }
        if destinations.draft.isEmpty {
            return "Add a destination before you schedule a show."
        }
        return "Schedules one show across your destinations. Stream creates the YouTube events; other services are scheduled at their own sites."
    }

    /// One destination of the current plan: its outcome, where to finish a
    /// manual one, and the event Stream created for it.
    @ViewBuilder
    private func scheduleRows(_ target: ProviderShowSchedulingCoordinator.Target) -> some View {
        LabeledContent {
            Text(target.state.label)
                .foregroundStyle(.studioSecondary)
        } label: {
            SettingsRowLabel(title: target.name, subtitle: target.detail.isEmpty ? nil : target.detail)
        }
        if target.state == .manualRequired, let provider = target.binding?.provider {
            LabeledContent("\(provider.name) Account and Access Help") {
                Link("Open", destination: provider.repairURL)
                    .accessibilityLabel("Open \(provider.name) account / access repair")
            }
            .padding(.leading, 16)
        }
        if let id = target.eventID {
            LabeledContent("Event ID") {
                Text(id)
                    .font(.callout.monospaced())
                    .foregroundStyle(.studioSecondary)
                    .textSelection(.enabled)
            }
            .padding(.leading, 16)
            SettingsDrillInRow("Edit Event") {
                if let event = accounts.snapshot(.youtube).events.first(where: { $0.id == id }) { openAccountPage(.event(.init(event: event))) }
            }
            .disabled(!accounts.snapshot(.youtube).events.contains(where: { $0.id == id && $0.state == .upcoming }) || !scheduledEventWriteAvailable)
            .padding(.leading, 16)
        }
    }

    private func chooseThumbnail(_ event: ProviderEvent) {
        guard let channel else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.jpeg, .png]
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 2_097_152 else { throw ProviderFailure(.invalidRequest) }
            let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
            let image = try file.read(upToCount: 2_097_153) ?? Data()
            guard image.count <= 2_097_152,
                  let source = CGImageSourceCreateWithData(image as CFData, nil), CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...4_096).contains(width), (1...4_096).contains(height),
                  CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 256] as CFDictionary) != nil else { throw ProviderFailure(.invalidRequest) }
            let mime: String
            if image.starts(with: [137,80,78,71,13,10,26,10]) { mime = "image/png" }
            else if image.starts(with: [255,216,255]) { mime = "image/jpeg" }
            else { throw ProviderFailure(.invalidRequest) }
            thumbnail = .init(eventID: event.id, channelID: channel.id, title: event.title, image: image, mimeType: mime)
            importError = nil
        } catch { importError = "Choose a valid JPEG or PNG thumbnail no larger than 2 MiB or 4096 pixels per side." }
    }
    private func importDestination() {
        guard let channel else { return }
        let provider = provider, event = event, endpoint = twitchEndpoint
        importing = true; importError = nil
        importJob?.cancel()
        let attempt = UUID(); importID = attempt
        importJob = Task {
            defer { if importID == attempt { importing = false } }
            do {
                let connection = try await accounts.importConnection(provider: provider, channel: channel, event: provider == .restream ? nil : event, endpoint: endpoint)
                guard !Task.isCancelled, importID == attempt, self.provider == provider, channelID == channel.id,
                      provider != .twitch || twitchEndpoint == endpoint else { return }
                if provider == .restream { destinations.createRestreamRelay(connection: connection) }
                else { destinations.createManaged(provider: provider, channel: channel, event: event, connection: connection) }
            } catch {
                if !Task.isCancelled, !(error is CancellationError), importID == attempt, self.provider == provider,
                   channelID == channel.id, provider != .twitch || twitchEndpoint == endpoint {
                    importError = (error as? ProviderFailure ?? ProviderFailure(.unavailable)).localizedDescription
                }
            }
        }
    }
}

private struct ThumbnailSelection {
    let eventID: String, channelID: String, title: String
    let image: Data
    let mimeType: String
}

private struct EventEditorSelection: Identifiable, Hashable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    let id = UUID()
    let event: ProviderEvent?
}

/// Create a YouTube event, or edit an upcoming one. The host supplies the
/// title; Cancel and Save both leave the page.
private struct YouTubeEventEditor: View {
    let selection: EventEditorSelection
    var save: (YouTubeEventDraft) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = YouTubeEventDraft()
    @State private var timezone = TimeZone.current.identifier

    var body: some View {
        SettingsForm {
            SettingsSection("Event",
                            footer: "Saving applies this privacy choice. Automatic start and stop and the event’s other settings are kept. A scheduled time doesn’t let Stream publish by itself. Stream sends one request; after an unclear error, refresh before you create the event again.") {
                ProviderEventDraftFields(draft: $draft, timezone: $timezone)
            }
            Section {
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                    Button("Save to YouTube") { save(draft); dismiss() }
                        .disabled((try? draft.validate()) == nil)
                }
            }
        }
        .onAppear {
            if let event = selection.event {
                draft = .init(title: event.title, description: event.description,
                    privacy: .init(rawValue: event.privacy ?? "private") ?? .private,
                    scheduledAt: event.scheduledAt ?? Date().addingTimeInterval(3_600))
            }
        }
    }
}

/// API values stay labeled independently of the local publisher acknowledgment.
/// A self-contained block rather than form rows: it is also shown on its own,
/// outside a form.
struct ProviderBroadcastStatus: View {
    @ObservedObject var accounts: ProviderAccountSession
    let binding: ProviderDestinationBinding
    /// Rendering clock injection keeps expiry tests independent of account publication.
    var now: (@MainActor () -> Date)? = nil
    private var snapshot: ProviderAccountSnapshot { accounts.snapshot(binding.provider) }
    private var event: ProviderEvent? { accounts.eventReceipt(binding) }
    private var publicURL: URL? {
        if let url = event?.publicURL { return url }
        if binding.provider == .twitch { return snapshot.channels.first { $0.id == binding.channelID }?.publicURL }
        return nil
    }
    var body: some View {
        // The mounted child owns expiry even when account/publisher state is idle.
        // This schedule renders cached state only; it never polls the provider.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            statusContent(at: now?() ?? context.date)
        }
    }
    private func statusContent(at time: Date) -> some View {
        let reading = accounts.viewerReading(binding, now: time)
        let fresh = accounts.event(binding, at: time) != nil
        let state = fresh ? event?.state.rawValue ?? "unknown" : "unknown"
        return VStack(alignment: .leading, spacing: 4) {
            Text("Remote event: \(state) · Viewers: \(reading.count.map(String.init) ?? "unavailable")")
                .studioTextStyle(.callout).foregroundStyle(.studioSecondary)
            if let date = reading.readAt {
                Text("Viewer reading: \(date.formatted(date: .omitted, time: .standard)) · \(reading.freshness.rawValue)")
                    .studioTextStyle(.callout).foregroundStyle(.studioSecondary)
            }
            if let event {
                Text(fresh ? "Remote state read \(event.verifiedAt.formatted(date: .omitted, time: .standard))" : "Remote state read \(event.verifiedAt.formatted(date: .omitted, time: .standard)) · stale; refresh to verify.")
                    .studioTextStyle(.callout).foregroundStyle(fresh ? Color.secondary : Color.orange)
            }
            if let failure = snapshot.failure {
                SettingsNotice(failure.localizedDescription)
            }
            HStack {
                Button("Refresh Remote State") { accounts.refreshLive(binding) }.disabled(snapshot.isWorking || !accounts.canRequest(binding.provider))
                if let url = publicURL {
                    Link(binding.provider == .twitch ? "Open Channel" : "Open Broadcast", destination: url)
                    Button("Copy Link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string) }
                }
            }
        }
    }
}

/// The fields a scheduled event is made of, as form rows.
private struct ProviderEventDraftFields: View {
    @Binding var draft: YouTubeEventDraft
    @Binding var timezone: String
    private var zone: TimeZone { TimeZone(identifier: timezone) ?? .current }
    var body: some View {
        TextField("Title", text: $draft.title, prompt: Text("1–100 characters"))
            .accessibilityLabel("Title (1–100 characters)")
        VStack(alignment: .leading, spacing: 4) {
            Text("Description")
            TextEditor(text: $draft.description)
                .frame(minHeight: 72)
                .accessibilityLabel("Description (up to 5,000 characters)")
            Text("Up to 5,000 characters.")
                .studioTextStyle(.callout)
                .foregroundStyle(.studioSecondary)
        }
        Picker("Timezone", selection: $timezone) { ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) } }
        DatePicker("Scheduled Start", selection: $draft.scheduledAt, in: Date()...)
            .environment(\.timeZone, zone)
            .accessibilityLabel("Scheduled start")
        LabeledContent {
            Text(draft.scheduledAt.formatted(.iso8601))
                .monospacedDigit()
                .foregroundStyle(.studioSecondary)
        } label: {
            SettingsRowLabel(title: "Exact Start", subtitle: "The service receives this exact moment.")
        }
        Picker("Privacy", selection: $draft.privacy) { ForEach(YouTubeEventDraft.Privacy.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
    }
}

/// Schedule one show across several destinations. The host supplies the
/// title; Cancel and Schedule both leave the page.
struct ProviderShowSchedulingEditor: View {
    @ObservedObject var coordinator: ProviderShowSchedulingCoordinator
    let destinations: [StreamDestination]
    @State private var draft = YouTubeEventDraft()
    @State private var timezone = TimeZone.current.identifier
    @State private var selected: Set<UUID> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SettingsForm {
            SettingsSection("Show") {
                ProviderEventDraftFields(draft: $draft, timezone: $timezone)
            }
            SettingsSection("Destinations",
                            footer: "Stream creates one event for each YouTube channel you own that doesn’t already have an event selected. Other destinations have to be scheduled at their own service. Existing event IDs are kept. Upload a thumbnail or edit an event from the service’s account page afterwards. Scheduling doesn’t connect an ingest, publish, or start any output.") {
                if destinations.isEmpty {
                    SettingsEmptyRow("No destinations yet.")
                }
                ForEach(destinations.prefix(64)) { destination in
                    destinationToggle(destination)
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                    Button("Schedule Selected Destinations") {
                        coordinator.schedule(draft, timezone: timezone, destinations: destinations.filter { selected.contains($0.id) })
                        dismiss()
                    }
                    .disabled(selected.isEmpty || (try? draft.validate()) == nil || !coordinator.targets.isEmpty)
                }
            }
        }
    }

    private func destinationToggle(_ destination: StreamDestination) -> some View {
        let service = destination.providerBinding?.provider.name
        return Toggle(isOn: Binding(get: { selected.contains(destination.id) }, set: { if $0 { selected.insert(destination.id) } else { selected.remove(destination.id) } })) {
            SettingsRowLabel(title: destination.name, subtitle: service ?? "Manual or custom")
        }
        .accessibilityLabel("\(destination.name) · \(service ?? "Manual / custom")")
    }
}
