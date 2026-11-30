import SwiftUI

struct SceneBackupHistoryView: View {
    @EnvironmentObject private var workspace: StudioWorkspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Scene Backup History").font(.headline)
            Text("Restoring replaces scenes and styles after stopping local preview. Stop publishing, guest video return and device outputs, and let recordings finish first.")
            List(workspace.sceneBackups) { backup in
                HStack {
                    VStack(alignment: .leading) {
                        Text(backup.label)
                        Text(backup.document.scenes.map(\.name).joined(separator: ", ")).font(.caption)
                    }
                    Spacer()
                    Button("Restore") { Task { await workspace.restore(backup); dismiss() } }
                        .disabled(!workspace.canSwitch)
                }
            }
            Button("Close") { dismiss() }
        }.padding(20).frame(width: 620, height: 380)
    }
}
