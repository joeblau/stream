import AppKit
import Observation
import SwiftUI

enum MonitorFrameChannel: Equatable {
    case preview
    case program
    case secondaryPreview
    case secondaryProgram
}

/// Isolated `@Observable` sink for high-frequency monitor video frames (30–60 fps).
/// Keeping `CGImage?` off `StreamController` (`ObservableObject`) prevents video
/// ticks from triggering `objectWillChange` across 21+ SwiftUI views and the local
/// control dispatcher.
@MainActor
@Observable
final class MonitorFrameStore {
    var previewImage: CGImage?
    var programImage: CGImage?
    var secondaryPreviewImage: CGImage?
    var secondaryProgramImage: CGImage?

    func image(for channel: MonitorFrameChannel) -> CGImage? {
        switch channel {
        case .preview: previewImage
        case .program: programImage
        case .secondaryPreview: secondaryPreviewImage
        case .secondaryProgram: secondaryProgramImage
        }
    }
}

/// Zero-SwiftUI-diff AppKit layer view for live monitor video frames.
/// Updating `CALayer.contents` directly inside a disabled-animation transaction
/// avoids SwiftUI `Image` view diffing and layout churn at 30–60 fps.
private struct MonitorSurfaceLayerView: NSViewRepresentable {
    let image: CGImage?
    var cornerRadius: CGFloat = 0

    final class LayerHostView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.contentsGravity = .resize
            layer?.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override var isOpaque: Bool { true }
    }

    func makeNSView(context: Context) -> LayerHostView {
        LayerHostView(frame: .zero)
    }

    func updateNSView(_ nsView: LayerHostView, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nsView.layer?.contents = image
        nsView.layer?.cornerRadius = cornerRadius
        nsView.layer?.cornerCurve = .continuous
        nsView.layer?.masksToBounds = cornerRadius > 0
        CATransaction.commit()
    }
}

/// Leaf observer that reads ONLY the targeted channel on `MonitorFrameStore`,
/// keeping parent views (`MainWindowView`, `SecondaryCanvasPanelView`, etc.)
/// completely uninvalidated by 30–60 fps video ticks.
private struct LiveMonitorFrameContent<Overlay: View>: View {
    let frames: MonitorFrameStore
    let channel: MonitorFrameChannel
    let placeholder: String
    let size: CGSize
    var cornerRadius: CGFloat = 0
    let overlay: (CGRect) -> Overlay

    var body: some View {
        let image = frames.image(for: channel)
        ZStack {
            Color.black
            if let image {
                MonitorSurfaceLayerView(image: image, cornerRadius: cornerRadius)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "video.slash").font(.system(size: 36))
                    Text(placeholder)
                }
                .foregroundStyle(.secondary)
            }
            overlay(image == nil ? .zero : CGRect(origin: .zero, size: size))
        }
    }
}

/// One labeled studio monitor (W03, issue #66): PREVIEW shows the staged
/// composition (what edits mutate and Take publishes), PROGRAM shows the
/// outgoing composition the outputs emit.
struct PreviewView<Overlay: View>: View {
    private enum Source {
        case direct(CGImage?)
        case live(MonitorFrameStore, MonitorFrameChannel)
    }

    private let source: Source
    let label: String
    /// Status ring + label chip color.
    var accent: Color = Color.secondary.opacity(0.3)
    /// Emphasized ring (pending edits / live) vs the idle thin ring.
    var isHighlighted = false
    /// Placeholder text while no frames are flowing.
    var placeholder = "Preview off"
    /// Preview-only chrome drawn over the image; gets the fitted image rect.
    var canvasSize: CGSize
    var overlay: (CGRect) -> Overlay
    /// Corner radius of the monitor frame (0 = the square broadcast monitor).
    private var cornerRadius: CGFloat = 0
    /// The corner the label chip sits in.
    private var labelAlignment: Alignment = .topLeading
    private var showsBorder = true
    private let labelInset: CGFloat = 8

    private var labelShape: AnyShape {
        guard cornerRadius > 0 else { return AnyShape(Capsule()) }
        return AnyShape(RoundedRectangle(cornerRadius: max(0, cornerRadius - labelInset), style: .continuous))
    }

    /// The studio's main monitor rounds its corners and moves its label.
    func monitorChrome(cornerRadius: CGFloat, labelAlignment: Alignment, showsBorder: Bool) -> PreviewView {
        var copy = self
        copy.cornerRadius = cornerRadius
        copy.labelAlignment = labelAlignment
        copy.showsBorder = showsBorder
        return copy
    }

    init(image: CGImage?,
         label: String,
         accent: Color = Color.secondary.opacity(0.3),
         isHighlighted: Bool = false,
         placeholder: String = "Preview off",
         canvasSize: CGSize,
         @ViewBuilder overlay: @escaping (CGRect) -> Overlay) {
        self.source = .direct(image)
        self.label = label
        self.accent = accent
        self.isHighlighted = isHighlighted
        self.placeholder = placeholder
        self.canvasSize = canvasSize
        self.overlay = overlay
    }

    init(frames: MonitorFrameStore,
         channel: MonitorFrameChannel,
         label: String,
         accent: Color = Color.secondary.opacity(0.3),
         isHighlighted: Bool = false,
         placeholder: String = "Preview off",
         canvasSize: CGSize,
         @ViewBuilder overlay: @escaping (CGRect) -> Overlay) {
        self.source = .live(frames, channel)
        self.label = label
        self.accent = accent
        self.isHighlighted = isHighlighted
        self.placeholder = placeholder
        self.canvasSize = canvasSize
        self.overlay = overlay
    }

    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / canvasSize.width, geometry.size.height / canvasSize.height)
            let size = CGSize(width: canvasSize.width * scale, height: canvasSize.height * scale)
            Group {
                switch source {
                case .live(let frames, let channel):
                    LiveMonitorFrameContent(
                        frames: frames,
                        channel: channel,
                        placeholder: placeholder,
                        size: size,
                        cornerRadius: cornerRadius,
                        overlay: overlay
                    )
                case .direct(let image):
                    ZStack {
                        Color.black
                        if let image {
                            MonitorSurfaceLayerView(image: image, cornerRadius: cornerRadius)
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "video.slash").font(.system(size: 36))
                                Text(placeholder)
                            }
                            .foregroundStyle(.secondary)
                        }
                        overlay(image == nil ? .zero : CGRect(origin: .zero, size: size))
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                if showsBorder {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(isHighlighted ? accent : Color.secondary.opacity(0.7),
                                      lineWidth: isHighlighted ? 2 : 1)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: labelAlignment) {
                Text(label)
                    .font(.caption.weight(.bold))
                    .tracking(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background {
                        if cornerRadius > 0 {
                            StudioGlassBackdrop(shape: labelShape)
                        } else {
                            Capsule().fill(.black.opacity(0.65))
                        }
                    }
                    .foregroundStyle(isHighlighted ? accent : .primary)
                    .padding(labelInset)
                    .allowsHitTesting(false)
            }
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }
}

extension PreviewView where Overlay == EmptyView {
    /// The read-only monitor initializer (PROGRAM, and any monitor without
    /// canvas chrome).
    init(image: CGImage?,
         label: String,
         accent: Color = Color.secondary.opacity(0.3),
         isHighlighted: Bool = false,
         placeholder: String = "Preview off", canvasSize: CGSize) {
        self.init(image: image, label: label, accent: accent,
                  isHighlighted: isHighlighted, placeholder: placeholder,
                  canvasSize: canvasSize, overlay: { _ in EmptyView() })
    }

    init(frames: MonitorFrameStore,
         channel: MonitorFrameChannel,
         label: String,
         accent: Color = Color.secondary.opacity(0.3),
         isHighlighted: Bool = false,
         placeholder: String = "Preview off", canvasSize: CGSize) {
        self.init(frames: frames, channel: channel, label: label, accent: accent,
                  isHighlighted: isHighlighted, placeholder: placeholder,
                  canvasSize: canvasSize, overlay: { _ in EmptyView() })
    }
}
