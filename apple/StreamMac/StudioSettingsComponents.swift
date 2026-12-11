import SwiftUI

// The shared vocabulary of the settings window. Every group and every pushed
// page is built from these pieces, so margins, headers, rows and status copy
// read the same wherever they appear:
//
//   SettingsForm         the grouped, readable-width page container
//   .settingsPage(_:)    the title a pushed page shows in the toolbar
//   .settingsBottomBar() the window's bottom bar, for a group's first page
//   SettingsPaneHeader   the icon, name and one-line purpose that opens a group
//   SettingsSection      a titled group of rows with an optional footer
//   SettingsLink         a row that pushes a page (icon, subtitle, value, chevron)
//   SettingsValueRow     a label with a read-only value
//   SettingsSliderRow    a label with a slider and its value
//   SettingsStepperRow   a label with a stepper and its value
//   InspectorForm        the same grouped rows in a narrow column
//   SettingsNotice       an inline status line (info, success, warning, error)
//   SettingsEmptyRow     the placeholder row of an empty list

enum StudioSettingsMetrics {
    /// The sidebar's fixed width, as in System Settings.
    static let sidebarWidth: CGFloat = 220
    /// The widest a form's rows grow before the page starts adding margin.
    static let readableWidth: CGFloat = 720
    /// The glyph tile beside a row or a sidebar entry.
    static let rowTile: CGFloat = 22
    /// The glyph tile that opens a group.
    static let headerTile: CGFloat = 52
}

/// The rounded color tile behind a settings glyph, as in System Settings.
struct SettingsIconTile: View {
    let systemImage: String
    let tint: Color
    var size: CGFloat = StudioSettingsMetrics.rowTile

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A streaming service's own mark at row size ("YouTube", "Twitch", "Kick",
/// "X", "Restream"), for rows about that service.
struct SettingsBrandIcon: View {
    let service: String

    var body: some View {
        Image("Destination" + service)
            .resizable()
            .scaledToFit()
            .frame(width: StudioSettingsMetrics.rowTile, height: StudioSettingsMetrics.rowTile)
            .accessibilityHidden(true)
    }
}

/// The grouped form every settings page uses. Rows keep a readable measure in
/// a wide window by growing the scroll content's margins, so the scroller
/// stays at the window edge.
struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var width: CGFloat = 0

    var body: some View {
        Form(content: content)
            .formStyle(.grouped)
            .contentMargins(.horizontal, max(0, (width - StudioSettingsMetrics.readableWidth) / 2),
                            for: .scrollContent)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { width = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, new in width = new }
                }
            }
    }
}

extension View {
    /// Marks a pushed settings page: its title replaces the group's in the
    /// toolbar, and the toolbar's own Back and Forward stand in for the
    /// stack's back button.
    func settingsPage(_ title: String) -> some View {
        navigationTitle(title).navigationBarBackButtonHidden().settingsBottomBar()
    }

    /// Keeps the settings window's bottom bar at the foot of this page. A
    /// pushed page covers anything laid out around the navigation stack, so
    /// every page, pushed or not, carries the bar itself.
    func settingsBottomBar() -> some View {
        modifier(SettingsBottomBar())
    }

    /// The same readable measure as `SettingsForm`, for pages that scroll
    /// free-form content (help text, working surfaces).
    func settingsReadableWidth(_ width: CGFloat = StudioSettingsMetrics.readableWidth) -> some View {
        frame(maxWidth: width, alignment: .leading).frame(maxWidth: .infinity)
    }
}

private struct SettingsPageBottomBarKey: EnvironmentKey {
    static var defaultValue: AnyView? { nil }
}

extension EnvironmentValues {
    /// Fixed content every settings page keeps at its bottom edge, such as
    /// the bar that offers to apply pending changes. Set it on the split
    /// view: a pushed page doesn't see a value set on the navigation stack.
    var settingsPageBottomBar: AnyView? {
        get { self[SettingsPageBottomBarKey.self] }
        set { self[SettingsPageBottomBarKey.self] = newValue }
    }
}

private struct SettingsBottomBar: ViewModifier {
    @Environment(\.settingsPageBottomBar) private var bar

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if let bar { bar }
        }
    }
}

/// Opens a group: its icon, its name and one sentence on what it is for.
struct SettingsPaneHeader: View {
    let systemImage: String
    let tint: Color
    let title: String
    let summary: String

    var body: some View {
        Section {
            VStack(spacing: 6) {
                SettingsIconTile(systemImage: systemImage, tint: tint, size: StudioSettingsMetrics.headerTile)
                    .padding(.bottom, 2)
                Text(title)
                    .studioTextStyle(.title2, weight: .bold)
                Text(summary)
                    .studioTextStyle(.body)
                    .foregroundStyle(.studioSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }
}

/// A group of rows with an optional title above and explanation below. The
/// studio sets one explicit interface font, which flattens a form's own
/// header and footer typography; this restores it at the chosen text size.
struct SettingsSection<Content: View>: View {
    private let title: String?
    private let footer: String?
    private let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        Section {
            content
        } header: {
            if let title { Text(title).settingsSectionHeader() }
        } footer: {
            if let footer { Text(footer).settingsSectionFooter() }
        }
    }
}

/// The label of a settings row: an optional glyph tile, the title, and an
/// optional second line.
struct SettingsRowLabel: View {
    let title: String
    var subtitle: String?
    var systemImage: String?
    var tint: Color = .gray

    var body: some View {
        HStack(spacing: 10) {
            if let systemImage { SettingsIconTile(systemImage: systemImage, tint: tint) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .studioTextStyle(.callout)
                        .foregroundStyle(.studioSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A row that pushes a page onto the settings stack. `detail` is the short
/// current value shown before the chevron ("On", "Connected", "3").
struct SettingsLink<Value: Hashable, Icon: View>: View {
    private let title: String
    private let subtitle: String?
    private let detail: String?
    private let value: Value
    private let icon: Icon

    init(_ title: String, subtitle: String? = nil, detail: String? = nil, value: Value,
         @ViewBuilder icon: () -> Icon) {
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.value = value
        self.icon = icon()
    }

    var body: some View {
        NavigationLink(value: value) {
            HStack(spacing: 10) {
                icon
                SettingsRowLabel(title: title, subtitle: subtitle)
                Spacer(minLength: 8)
                if let detail {
                    Text(detail)
                        .foregroundStyle(.studioSecondary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityValue(detail ?? "")
    }
}

extension SettingsLink where Icon == SettingsIconTile? {
    init(_ title: String, subtitle: String? = nil, systemImage: String? = nil, tint: Color = .gray,
         detail: String? = nil, value: Value) {
        self.init(title, subtitle: subtitle, detail: detail, value: value) {
            systemImage.map { SettingsIconTile(systemImage: $0, tint: tint) }
        }
    }
}

/// A row that opens a page through a closure, for callers that do more than
/// push a value. Looks the same as `SettingsLink`.
struct SettingsDrillInRow: View {
    let title: String
    let isConnected: Bool
    let action: () -> Void

    init(_ title: String, isConnected: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isConnected = isConnected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                Spacer(minLength: 8)
                if isConnected { Text("Connected").foregroundStyle(.studioSecondary) }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isConnected ? "Connected" : "")
    }
}

/// A label with a read-only value on the trailing edge.
struct SettingsValueRow: View {
    let title: String
    let value: String
    var monospacedDigits = false

    init(_ title: String, value: String, monospacedDigits: Bool = false) {
        self.title = title
        self.value = value
        self.monospacedDigits = monospacedDigits
    }

    var body: some View {
        LabeledContent(title) {
            Group {
                if monospacedDigits { Text(value).monospacedDigit() } else { Text(value) }
            }
            .foregroundStyle(.studioSecondary)
            .multilineTextAlignment(.trailing)
            .textSelection(.enabled)
        }
    }
}

/// An inline status line inside a section. The icon carries the color; the
/// sentence stays in the text color so it reads at every contrast setting.
struct SettingsNotice: View {
    enum Kind {
        case info, success, warning, error

        var systemImage: String {
            switch self {
            case .info: "info.circle.fill"
            case .success: "checkmark.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .error: "xmark.octagon.fill"
            }
        }

        var tint: Color {
            switch self {
            case .info: .secondary
            case .success: .green
            case .warning: .orange
            case .error: .red
            }
        }

        var spokenPrefix: String {
            switch self {
            case .info: ""
            case .success: "Ready: "
            case .warning: "Warning: "
            case .error: "Error: "
            }
        }
    }

    let text: String
    var kind: Kind = .warning
    var systemImage: String?

    init(_ text: String, kind: Kind = .warning, systemImage: String? = nil) {
        self.text = text
        self.kind = kind
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage ?? kind.systemImage)
                .foregroundStyle(kind.tint)
        }
        .studioTextStyle(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.spokenPrefix + text)
    }
}

/// The single quiet row an empty list shows in place of its items.
struct SettingsEmptyRow: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .foregroundStyle(.studioSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A settings form row: the label on the leading edge, the slider and its
/// value on the trailing edge, like every other control in a grouped form.
/// The value snaps to `step` in the binding rather than through `Slider`'s
/// `step:`, which on macOS draws a tick mark for every step (forty for the
/// mic volume); VoiceOver increments still move exactly one step.
struct SettingsSliderRow: View {
    let title: String
    var accessibilityLabel: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let valueText: String
    let accessibilityValue: String

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { value }, set: { value = snapped($0) }), in: range) {
                    Text(accessibilityLabel ?? title)
                }
                .labelsHidden()
                .frame(minWidth: 140, maxWidth: 240)
                .accessibilityValue(Text(accessibilityValue))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: value = snapped(value + step)
                    case .decrement: value = snapped(value - step)
                    @unknown default: break
                    }
                }
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.studioSecondary)
                    .frame(minWidth: 64, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        } label: {
            Text(title)
        }
    }

    private func snapped(_ raw: Double) -> Double {
        guard raw.isFinite, step > 0 else { return value }
        let steps = ((raw - range.lowerBound) / step).rounded()
        return min(range.upperBound, max(range.lowerBound, range.lowerBound + steps * step))
    }
}

/// A settings form row for a whole number: the label on the leading edge, the
/// value in words ("Off", "30 min") and a stepper on the trailing edge.
struct SettingsStepperRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    let valueText: String

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.studioSecondary)
                    .accessibilityHidden(true)
                Stepper(title, value: $value, in: range, step: step)
                    .labelsHidden()
                    .accessibilityValue(Text(valueText))
            }
        } label: {
            Text(title)
        }
    }
}

/// The grouped form of a narrow column, such as the studio window's
/// inspector. It is the same sections and rows as a settings page, drawn on
/// the column's own material instead of a page background.
struct InspectorForm<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        Form(content: content)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 0, for: .scrollContent)
    }
}

extension View {
    /// Section header and footer typography at the chosen interface text
    /// size: headers bold, footers one step smaller.
    func settingsSectionHeader() -> some View {
        studioTextStyle(.headline, weight: .bold)
    }

    func settingsSectionFooter() -> some View {
        studioTextStyle(.callout)
    }
}

// MARK: - General › Appearance

/// Interface settings are machine-local; project exports carry no producer's
/// accessibility preferences or permission choices.
struct StudioInterfacePreferences: View {
    @AppStorage("studio.interface.textSize") private var textSize = 13.0
    @AppStorage("studio.interface.increaseContrast") private var increaseContrast = false
    @AppStorage("studio.interface.reduceMotion") private var reduceMotion = false
    var body: some View {
        SettingsSliderRow(title: "Text Size", accessibilityLabel: "Interface text size",
                          value: $textSize, range: 11...20, step: 1,
                          valueText: "\(Int(textSize)) pt", accessibilityValue: "\(Int(textSize)) points")
        Toggle("Increase Contrast", isOn: $increaseContrast)
            .accessibilityLabel("Increase interface contrast")
        Toggle("Reduce Motion", isOn: $reduceMotion)
            .accessibilityLabel("Reduce interface motion")
    }
}
