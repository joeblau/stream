import SwiftUI

/// The rows of a "Chat Archive" section: whether public chat is saved with a
/// recording, and how long finished archives are kept.
struct RecordingChatPreferencesView: View {
    @ObservedObject var recorder: RecordingController

    var body: some View {
        Group {
            Toggle("Save Public Chat", isOn: $recorder.preferences.chatArchive.enabled)
                .accessibilityLabel("Archive public chat with recordings")
            if recorder.preferences.chatArchive.enabled {
                Toggle("Include Author Names", isOn: $recorder.preferences.chatArchive.includeAuthors)
                Picker("Keep", selection: $recorder.preferences.chatArchive.retentionDays) {
                    Text("Until Removed").tag(0)
                    Text("7 Days").tag(7)
                    Text("30 Days").tag(30)
                    Text("90 Days").tag(90)
                }
                .accessibilityLabel("Keep completed chat archives")
            }
        }
        .disabled(recorder.state.isActive)
    }
}
