import Foundation
import SwiftUI
import StreamCore

/// Outputs › Secondary Canvas: the sections of the page, for the settings
/// form that hosts it. Edits the secondary layout of the scene in Preview.
struct SecondaryCanvasPanelView: View {
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @EnvironmentObject private var previewProgram: PreviewProgramModel
    @EnvironmentObject private var scenes: SceneStore
    @State private var showGuides = true

    var body: some View {
        let scene = previewProgram.stagedScene
        let layout = scene?.secondaryCanvas

        SettingsSection(footer: layout == nil
                        ? "A secondary canvas is a second, vertical layout of the same scene. It starts as a copy of Program's geometry."
                        : "Size can change while no output is running.") {
            LabeledContent {
                Button("Copy Program Geometry") { copyProgramGeometry() }
            } label: {
                SettingsRowLabel(title: "Program Geometry", subtitle: copySubtitle(scene: scene, layout: layout))
            }
            if let layout {
                LabeledContent {
                    Button("Link All Geometry") { edit { $0.placements = [:] } }
                } label: {
                    SettingsRowLabel(title: "Linked Geometry",
                                     subtitle: "Makes every layer follow its Program position and visibility again.")
                }
                Picker("Size", selection: Binding(get: {
                    layout.size.width == 1080 ? 1080 : 720
                }, set: { width in edit { $0.size = GraphSize(width: Double(width), height: Double(width * 16 / 9)) } })) {
                    Text("720 × 1280").tag(720)
                    Text("1080 × 1920").tag(1080)
                }
                .accessibilityLabel("Secondary size")
                .disabled(controller.outputSessionActive)
                if controller.outputSessionActive {
                    SettingsNotice("The output stays at \(controller.activeSecondaryProfile.canvasWidth) × \(controller.activeSecondaryProfile.canvasHeight) while an output is running.",
                                   kind: .info)
                }
            }
        }

        if let scene, let layout {
            SettingsSection("Monitors",
                            footer: "Drag a layer in Secondary Preview to give it its own placement in this layout. Playback, timers and PDF pages stay shared with Program.") {
                monitors(layout)
            }

            SettingsSection("Layers",
                            footer: "Turning a layer off hides it in this layout only, and gives it its own geometry. Follow Program links a layer to its Program position and visibility again.") {
                if scene.layers.isEmpty {
                    SettingsEmptyRow("This scene has no layers yet.")
                }
                ForEach(scene.layers) { layer in
                    layerRows(layer, in: scene, layout: layout)
                }
            }

            SettingsSection("Platform Safe Zone",
                            footer: "The guides outline the part of the frame to keep clear of a platform's own buttons and captions. Each edge can be inset by up to 40%.") {
                Toggle("Show Guides in Secondary Preview", isOn: $showGuides)
                guideSlider("Top", value: layout.safeZone.top) { $0.safeZone.top = $1 }
                guideSlider("Bottom", value: layout.safeZone.bottom) { $0.safeZone.bottom = $1 }
                guideSlider("Left", value: layout.safeZone.left) { $0.safeZone.left = $1 }
                guideSlider("Right", value: layout.safeZone.right) { $0.safeZone.right = $1 }
            }

            SecondaryCanvasRecordingView(recorder: controller.secondaryRecorder)
        }
    }

    private func copySubtitle(scene: Scene?, layout: SecondaryCanvasLayout?) -> String {
        if scene == nil { return "There is no scene in Preview to give a secondary layout." }
        if layout == nil { return "This scene has no secondary layout yet. Copy Program's geometry to start one." }
        return "Replaces every layer's placement here with a copy of its Program position and visibility."
    }

    /// Starts the scene's secondary layout from Program's geometry, or
    /// resets the placements of the one it has.
    private func copyProgramGeometry() {
        guard let scene = previewProgram.stagedScene else { return }
        if scene.secondaryCanvas == nil {
            dispatcher.execute(.setSecondaryCanvas(.duplicated(from: scene), in: scene.id))
        } else {
            edit { $0.placements = SecondaryCanvasLayout.duplicated(from: scene).placements }
        }
    }

    private func monitors(_ layout: SecondaryCanvasLayout) -> some View {
        HStack(spacing: 12) {
            PreviewView(frames: controller.monitorFrames, channel: .secondaryPreview, label: "SECONDARY PREVIEW",
                accent: dispatcher.state.hasPendingStagedEdits ? .yellow : .secondary,
                isHighlighted: dispatcher.state.hasPendingStagedEdits,
                placeholder: controller.isPreviewing ? "Waiting for secondary layout…" : "Preview off",
                canvasSize: controller.secondaryStagedProfile.canvasSize) { rect in
                ZStack {
                    CanvasInteractionView(imageRect: rect, canvasSize: controller.secondaryStagedProfile.canvasSize, canvas: .secondary)
                    if showGuides { safeZone(layout.safeZone, rect: rect).allowsHitTesting(false) }
                }
            }
            PreviewView(frames: controller.monitorFrames, channel: .secondaryProgram, label: "SECONDARY PROGRAM",
                accent: dispatcher.state.stream.isLive ? .red : .secondary,
                isHighlighted: dispatcher.state.stream.isLive,
                placeholder: controller.isPreviewing ? "Take a secondary layout to Program" : "Preview off",
                canvasSize: controller.activeSecondaryProfile.canvasSize)
        }
        .frame(height: 300)
        // The secondary monitors render only while this row shows them.
        .onAppear { controller.setSecondaryMonitorsEnabled(true) }
        .onDisappear { controller.setSecondaryMonitorsEnabled(false) }
    }

    /// A layer's visibility switch and, while the layer has geometry of its
    /// own, the row that links it to Program again.
    @ViewBuilder
    private func layerRows(_ layer: LayerNode, in scene: Scene, layout: SecondaryCanvasLayout) -> some View {
        let independent = layout.placements[layer.id] != nil
        let locked = scene.isEffectivelyLocked(layer)
        Toggle(isOn: Binding(get: { layout.placements[layer.id]?.isVisible ?? layer.isVisible }, set: { visible in
            edit { value in
                let transform = value.placements[layer.id]?.transform ?? layer.transform
                value.placements[layer.id] = .init(transform: transform, isVisible: visible)
            }
        })) {
            SettingsRowLabel(title: layer.name, subtitle: independent ? "Independent geometry." : "Follows Program.")
        }
        .disabled(locked)
        if independent {
            LabeledContent {
                Button("Follow Program") { edit { $0.placements[layer.id] = nil } }
                    .disabled(locked)
                    .accessibilityLabel("Follow Program for \(layer.name) on secondary canvas")
            } label: {
                Text("Link to Program")
            }
            .padding(.leading, 16)
        }
    }

    private func edit(_ mutation: (inout SecondaryCanvasLayout) -> Void) {
        guard let scene = previewProgram.stagedScene, var layout = scene.secondaryCanvas else { return }
        mutation(&layout); dispatcher.execute(.setSecondaryCanvas(layout, in: scene.id))
    }

    private func guideSlider(_ title: String, value: Double, update: @escaping (inout SecondaryCanvasLayout, Double) -> Void) -> some View {
        SettingsSliderRow(
            title: title, accessibilityLabel: "Secondary canvas safe zone \(title)",
            value: Binding(get: { value }, set: { changed in edit { update(&$0, changed) } }),
            range: 0...0.4, step: 0.01,
            valueText: "\(Int((value * 100).rounded()))%",
            accessibilityValue: (0...0.4).contains(value)
                ? String(format: "%.1f percent", value * 100) : "Safe zone value unavailable")
    }

    private func safeZone(_ zone: SecondaryCanvasLayout.SafeZone, rect: CGRect) -> some View {
        Path { path in
            path.addRect(CGRect(x: rect.minX + rect.width * zone.left, y: rect.minY + rect.height * zone.top,
                width: rect.width * (1-zone.left-zone.right), height: rect.height * (1-zone.top-zone.bottom)))
        }.stroke(.yellow.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
    }
}

/// The secondary canvas's own recording: its record control, its options
/// and the last file it wrote.
private struct SecondaryCanvasRecordingView: View {
    @ObservedObject var recorder: RecordingController
    @EnvironmentObject private var controller: StreamController
    @EnvironmentObject private var programRecorder: RecordingController

    private var status: String {
        switch recorder.state {
        case .recording: "Recording."
        case .preparing: "Preparing to record."
        case .paused: "Recording is paused."
        case .stopping: "Finishing the recording."
        default: "Records the secondary canvas to a file of its own."
        }
    }

    var body: some View {
        SettingsSection("Recording") {
            LabeledContent {
                Button(recorder.canStop ? "Stop" : "Record") {
                    if recorder.canStop { recorder.stop() }
                    else { recorder.context = programRecorder.context; recorder.start(stream: controller) }
                }
                .disabled(!recorder.canStop && recorder.state.isActive)
                .accessibilityLabel(recorder.canStop ? "Stop Secondary Recording" : "Record Secondary Canvas")
            } label: {
                SettingsRowLabel(title: "Secondary Recording", subtitle: status)
            }
            LabeledContent {
                RecordingOptionsView(recorder: recorder)
            } label: {
                SettingsRowLabel(title: "Recording Options", subtitle: "File format, quality and where the recording is saved.")
            }
            if let error = recorder.lastError {
                SettingsNotice(error)
            }
            if let url = recorder.lastRecordingURL {
                LabeledContent {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .accessibilityLabel("Reveal Secondary File")
                } label: {
                    SettingsRowLabel(title: "Last Recording", subtitle: url.lastPathComponent)
                }
            }
        }
    }
}
