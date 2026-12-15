import AppKit
import SwiftUI

private struct StudioTextScaleKey: EnvironmentKey { static let defaultValue = 1.0 }

private struct StudioIncreaseContrastKey: EnvironmentKey {
    static let defaultValue = false
}

private struct StudioReduceMotionKey: EnvironmentKey {
    static let defaultValue = false
}

private struct StudioKeyboardFocusVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var studioTextScale: Double {
        get { self[StudioTextScaleKey.self] }
        set { self[StudioTextScaleKey.self] = newValue }
    }
    var studioIncreaseContrast: Bool {
        get { self[StudioIncreaseContrastKey.self] }
        set { self[StudioIncreaseContrastKey.self] = newValue }
    }
    var studioReduceMotion: Bool {
        get { self[StudioReduceMotionKey.self] }
        set { self[StudioReduceMotionKey.self] = newValue }
    }
    var studioKeyboardFocusVisible: Bool {
        get { self[StudioKeyboardFocusVisibleKey.self] }
        set { self[StudioKeyboardFocusVisibleKey.self] = newValue }
    }
}

/// Tracks whether the operator is currently navigating by keyboard (Tab,
/// Shift-Tab/Backtab, arrow keys, or Full Keyboard Access traversal) versus
/// pointer clicks. Focus indicators remain hidden during mouse clicks and
/// become visible only during keyboard traversal.
@MainActor
final class StudioKeyboardFocusMonitor: ObservableObject {
    static let shared = StudioKeyboardFocusMonitor()
    static let didChangeNotification = Notification.Name("StudioKeyboardFocusMonitorDidChange")

    @Published private(set) var isKeyboardNavigating = false
    private var monitor: Any?

    private init() {}

    func ensureInstalled() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleEvent(event)
            }
            return event
        }
    }

    func setKeyboardNavigating(_ navigating: Bool) {
        guard isKeyboardNavigating != navigating else { return }
        isKeyboardNavigating = navigating
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func handleEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            setKeyboardNavigating(false)
        case .keyDown:
            if Self.isKeyboardNavigationKey(event) {
                setKeyboardNavigating(true)
            }
        default:
            break
        }
    }

    static func isKeyboardNavigationKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 48 || (123...126).contains(event.keyCode) {
            return true
        }
        if event.charactersIgnoringModifiers == "\u{19}" {
            return true
        }
        if NSApp?.isFullKeyboardAccessEnabled == true {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers.contains(.control), [120, 99, 118, 96, 97, 98, 100].contains(event.keyCode) {
                return true
            }
            if [115, 119, 116, 121].contains(event.keyCode) {
                return true
            }
        }
        return false
    }

    static func drawAppKitFocusRing(in view: NSView, cornerRadius: CGFloat = 5) {
        guard shared.isKeyboardNavigating,
              let window = view.window,
              window.isKeyWindow,
              window.firstResponder === view else { return }
        let highContrast = window.appearance?.name == .accessibilityHighContrastDarkAqua
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let ringColor = highContrast
            ? NSColor.labelColor
            : NSColor.controlAccentColor.withAlphaComponent(0.85)
        ringColor.setStroke()
        let path = NSBezierPath(
            roundedRect: view.bounds.insetBy(dx: 1, dy: 1),
            xRadius: cornerRadius,
            yRadius: cornerRadius
        )
        path.lineWidth = 1.5
        path.stroke()
    }
}

struct StudioInterfaceModifier: ViewModifier {
    @ObservedObject private var keyboardFocus = StudioKeyboardFocusMonitor.shared
    @AppStorage("studio.interface.textSize") private var textSize = 13.0
    @AppStorage("studio.interface.increaseContrast") private var increaseContrast = false
    @AppStorage("studio.interface.reduceMotion") private var reduceMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.colorSchemeContrast) private var systemContrast
    func body(content: Content) -> some View {
        content
            .font(.system(size: min(20, max(11, textSize))))
            .environment(\.studioTextScale, min(20, max(11, textSize)) / 13)
            .environment(\.dynamicTypeSize, textSize >= 18 ? .accessibility1 : textSize >= 16 ? .xxxLarge : textSize >= 14 ? .xLarge : .large)
            .background(StudioContrastAttachment(increaseContrast: increaseContrast))
            .environment(\.studioIncreaseContrast, increaseContrast || systemContrast == .increased)
            .environment(\.studioReduceMotion, reduceMotion || systemReduceMotion)
            .environment(\.studioKeyboardFocusVisible, keyboardFocus.isKeyboardNavigating)
            .transaction { if reduceMotion || systemReduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
            // Keep focus rings hidden during mouse/pointer clicks, and reveal
            // focus indicators during keyboard traversal (Tab/arrows/FKA).
            .focusEffectDisabled(!keyboardFocus.isKeyboardNavigating)
            .onAppear { keyboardFocus.ensureInstalled() }
    }
}

private struct StudioKeyboardFocusRingModifier: ViewModifier {
    let isFocused: Bool
    let cornerRadius: CGFloat
    let onAccent: Bool
    @Environment(\.studioKeyboardFocusVisible) private var keyboardFocusVisible
    @Environment(\.studioIncreaseContrast) private var increaseContrast
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let ringColor: Color = if onAccent {
            .white
        } else if increaseContrast {
            colorScheme == .dark ? .white : .black
        } else {
            Color.accentColor.opacity(0.85)
        }
        content.overlay {
            if keyboardFocusVisible && isFocused {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(ringColor, lineWidth: 1.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension View {
    func studioKeyboardFocusRing(isFocused: Bool, cornerRadius: CGFloat = 6, onAccent: Bool = false) -> some View {
        modifier(StudioKeyboardFocusRingModifier(isFocused: isFocused, cornerRadius: cornerRadius, onAccent: onAccent))
    }
}

/// Native controls use the accessible appearance where macOS exposes it.
/// Some systems alias that appearance to Dark Aqua, so app-owned semantic
/// text/panel styles also implement the preference. Monitor pixels are never
/// filtered or recolored to increase interface contrast.
private struct StudioContrastAttachment: NSViewRepresentable {
    let increaseContrast: Bool
    final class Attachment: NSView {
        var enabled = false
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        func apply() { window?.appearance = enabled ? NSAppearance(named: .accessibilityHighContrastDarkAqua) : nil }
    }
    func makeNSView(context: Context) -> Attachment {
        let view = Attachment(); view.enabled = increaseContrast; return view
    }
    func updateNSView(_ nsView: Attachment, context: Context) {
        nsView.enabled = increaseContrast; nsView.apply()
    }
}

/// Secondary interface copy remains fully legible in the app contrast mode;
/// source imagery and explicitly colored media content keep their own colors.
struct StudioSecondaryStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        if environment.studioIncreaseContrast {
            return AnyShapeStyle(environment.colorScheme == .dark ? Color.white : Color.black)
        }
        return AnyShapeStyle(.secondary)
    }
}
extension ShapeStyle where Self == StudioSecondaryStyle {
    static var studioSecondary: StudioSecondaryStyle { .init() }
}

private struct StudioPanelSurface: ViewModifier {
    @Environment(\.studioIncreaseContrast) private var increaseContrast
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(increaseContrast ? .hidden : .automatic)
            .background { if increaseContrast { colorScheme == .dark ? Color.black : Color.white } }
            .overlay {
                if increaseContrast {
                    Rectangle().stroke(colorScheme == .dark ? Color.white : Color.black, lineWidth: 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}
extension View {
    func studioPanelSurface() -> some View { modifier(StudioPanelSurface()) }
}

/// macOS semantic Font styles do not scale when Dynamic Type changes. Scale
/// interface copy explicitly; media graphics and pixel dimensions are untouched.
private struct StudioTextStyle: ViewModifier {
    @Environment(\.studioTextScale) private var scale
    let style: Font.TextStyle
    let weight: Font.Weight?
    private var points: CGFloat {
        switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout, .subheadline: 12
        case .caption: 11
        case .caption2, .footnote: 10
        @unknown default: 13
        }
    }
    func body(content: Content) -> some View {
        content.font(.system(size: points * scale, weight: weight ?? (style == .headline ? .semibold : .regular)))
    }
}
extension View {
    func studioTextStyle(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> some View {
        modifier(StudioTextStyle(style: style, weight: weight))
    }
}

/// Liquid Glass on macOS 26+, the closest bordered equivalent before that.
struct StudioGlassButtonStyle: ViewModifier {
    let prominent: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.studioIncreaseContrast) private var increasedContrast
    @Environment(\.colorSchemeContrast) private var systemContrast

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency, !increasedContrast, systemContrast != .increased {
            if prominent {
                content.buttonStyle(.glassProminent).buttonBorderShape(.capsule)
            } else {
                content.buttonStyle(.glass).buttonBorderShape(.capsule)
            }
        } else if prominent {
            content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        } else {
            content.buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }
}
