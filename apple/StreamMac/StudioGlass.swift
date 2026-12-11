import SwiftUI

/// Continuous corner radii shared across Liquid Glass cards, pills, and controls.
enum StudioChromeMetrics {
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 8
    static let compactRadius: CGFloat = 6
    /// The title row of the scenes, layers and chat columns, so the three
    /// headers line up across the window.
    static let columnHeaderHeight: CGFloat = 44
}

/// Place the material behind floating controls so text and program imagery stay crisp.
struct StudioGlassBackdrop<S: Shape>: View {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.studioIncreaseContrast) private var increasedContrast
    @Environment(\.colorSchemeContrast) private var systemContrast

    var body: some View {
        Group {
            if reduceTransparency || increasedContrast || systemContrast == .increased {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else if #available(macOS 26, *) {
                Color.clear.glassEffect(.regular, in: shape)
            } else {
                shape.fill(.regularMaterial)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Groups sibling Liquid Glass controls in one `GlassEffectContainer` on macOS 26+
/// so neighboring pills share a single sampling pass and morph cleanly.
struct StudioGlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.studioIncreaseContrast) private var increasedContrast
    @Environment(\.colorSchemeContrast) private var systemContrast

    var body: some View {
        if #available(macOS 26, *), !reduceTransparency, !increasedContrast, systemContrast != .increased {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Interactive Liquid Glass surface for floating pills and grouped controls,
/// automatically degrading to an opaque surface when transparency is reduced.
private struct StudioInteractiveGlassModifier<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.studioIncreaseContrast) private var increasedContrast
    @Environment(\.colorSchemeContrast) private var systemContrast

    func body(content: Content) -> some View {
        if reduceTransparency || increasedContrast || systemContrast == .increased {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.22), lineWidth: 1))
        } else if #available(macOS 26, *) {
            if let tint {
                content.glassEffect(.regular.tint(tint).interactive(), in: shape)
            } else {
                content.glassEffect(.regular.interactive(), in: shape)
            }
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
        }
    }
}

/// Lets macOS 26+ sheets and popovers render their native Liquid Glass surface
/// without glass-on-glass stacking, while falling back cleanly on earlier macOS
/// releases or high-contrast / reduced-transparency modes.
private struct StudioPresentationSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.studioIncreaseContrast) private var increasedContrast
    @Environment(\.colorSchemeContrast) private var systemContrast

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency, !increasedContrast, systemContrast != .increased {
            content
        } else {
            content.presentationBackground { StudioGlassBackdrop(shape: Rectangle()) }
        }
    }
}

extension View {
    func studioInteractiveGlass<S: Shape>(in shape: S, tint: Color? = nil) -> some View {
        modifier(StudioInteractiveGlassModifier(shape: shape, tint: tint))
    }

    private func studioPresentation() -> some View {
        modifier(StudioPresentationSurface())
    }

    func studioSheet<Sheet: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                  @ViewBuilder content: @escaping () -> Sheet) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().studioPresentation() }
    }

    func studioSheet<Item: Identifiable, Sheet: View>(item: Binding<Item?>,
                                                      @ViewBuilder content: @escaping (Item) -> Sheet) -> some View {
        sheet(item: item) { content($0).studioPresentation() }
    }

    func studioPopover<Panel: View>(isPresented: Binding<Bool>, arrowEdge: Edge = .top,
                                    @ViewBuilder content: @escaping () -> Panel) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) { content().studioPresentation() }
    }

    func studioPopover<Item: Identifiable, Panel: View>(item: Binding<Item?>,
                                                        @ViewBuilder content: @escaping (Item) -> Panel) -> some View {
        popover(item: item) { content($0).studioPresentation() }
    }
}
