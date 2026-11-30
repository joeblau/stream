import SwiftUI

/// Place the material behind controls so text and program imagery stay crisp.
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

extension View {
    func studioGlassNavigation() -> some View {
        scrollContentBackground(.hidden)
            .background { StudioGlassBackdrop(shape: RoundedRectangle(cornerRadius: 16, style: .continuous)) }
            .padding(6)
    }

    private func studioPresentation() -> some View {
        modifier(StudioGlassButtonStyle(prominent: false))
            .presentationBackground { StudioGlassBackdrop(shape: Rectangle()) }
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
