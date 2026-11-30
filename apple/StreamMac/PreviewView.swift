import SwiftUI

/// One labeled studio monitor (W03, issue #66): PREVIEW shows the staged
/// composition (what edits mutate and Take publishes), PROGRAM shows the
/// outgoing composition the outputs emit. The label is persistent — a monitor
/// is always identifiable — and the accent ring carries status: yellow on
/// preview while staged edits are unpublished, red on program while live.
///
/// S04 (issue #72): an optional `overlay` receives the FITTED IMAGE RECT in
/// local coordinates, so preview-only chrome (canvas selection, handles, snap
/// guides) can draw directly over the monitor image — in SwiftUI, never in
/// the engine's composed frames. The PROGRAM monitor uses the default empty
/// overlay and stays read-only.
struct PreviewView<Overlay: View>: View {
    let image: CGImage?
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

    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / canvasSize.width, geometry.size.height / canvasSize.height)
            let size = CGSize(width: canvasSize.width * scale, height: canvasSize.height * scale)
            ZStack {
                Color.black
                if let image {
                    Image(decorative: image, scale: 1).resizable()
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "video.slash").font(.system(size: 36))
                        Text(placeholder)
                    }
                    .foregroundStyle(.secondary)
                }
                overlay(image == nil ? .zero : CGRect(origin: .zero, size: size))
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .overlay {
                Rectangle().strokeBorder(isHighlighted ? accent : Color.secondary.opacity(0.7),
                                         lineWidth: isHighlighted ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                Text(label)
                    .font(.caption.weight(.bold))
                    .tracking(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.65), in: Capsule())
                    .foregroundStyle(isHighlighted ? accent : .primary)
                    .padding(8)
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
}
