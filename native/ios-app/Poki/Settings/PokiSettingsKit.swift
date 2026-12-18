import SwiftUI

// The settings rows adapt element-hq/compound-ios (commit a1db8e1b), copyright 2023-2024 New Vector Ltd.,
// GNU Affero General Public License v3.0 only (Poki's own licence); see THIRD_PARTY_NOTICES.md:
// - Sources/Compound/List/ListRowLabel.swift: the icon on its own subtle ground beside the title, the
//   description 2 pt under the title, 30 pt icons that scale with the text and do not size the row;
// - Sources/Compound/List/ListRowDetails.swift and ListRowAccessory.swift: the value and the chevron trailing.
// The settings home's order (the profile on top, then groups of rows) is element-hq/element-x-ios (commit
// 4447399a), ElementX/Sources/Screens/Settings/SettingsScreen/View/SettingsScreen.swift.
// Changed (ESP-469): Poki's round blue-soft ground (amber when the row needs you) instead of Compound's
// rounded square and Poki's Tint colours. The system List provides navigation, swipe actions, search
// and Dynamic Type.

enum SettingsRowMetrics {
    static let iconSize: CGFloat = 28
    static let iconSpacing: CGFloat = 12
    static let maximumIconSize: CGFloat = 44
    // The circle can extend slightly beyond the text's line box within the system row insets.
    static let iconLineInset: CGFloat = -3
}

/// A settings icon: the symbol in Poki's blue on its soft round ground; amber while the row needs you.
struct SettingsIcon: View {
    var symbol: String
    var warns = false
    /// Grey instead of blue, for the entry at the bottom of the conversations.
    var neutral = false
    private let maximumSize: CGFloat
    @ScaledMetric(relativeTo: .body) private var size = SettingsRowMetrics.iconSize
    @ScaledMetric(relativeTo: .body) private var glyph = SettingsRowMetrics.iconSize / 2

    init(symbol: String, warns: Bool = false, neutral: Bool = false, size: CGFloat = SettingsRowMetrics.iconSize) {
        maximumSize = max(SettingsRowMetrics.maximumIconSize, size * 1.5)
        self.symbol = symbol
        self.warns = warns
        self.neutral = neutral
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
        _glyph = ScaledMetric(wrappedValue: size * 0.5, relativeTo: .body)
    }

    @Environment(\.startDesign) private var startDesign

    var body: some View {
        if let startDesign {
            StartIcon(design: startDesign, warns: warns) { Image(systemName: symbol) }
        } else {
            settingsIcon
        }
    }

    private var settingsIcon: some View {
        Image(systemName: symbol)
            .font(.system(size: glyph * min(1, maximumSize / size), weight: .semibold))
            .foregroundStyle(warns ? Tint.amberInk : neutral ? Color(.label) : Tint.blueText)
            .frame(width: min(size, maximumSize), height: min(size, maximumSize))
            .background(warns ? Tint.amberSoft : neutral ? Color(.tertiarySystemFill) : Tint.blueSoft, in: .circle)
            .accessibilityHidden(true)
    }
}

/// A part of Poki as a row on the settings home: its icon, its name with what is in there under it, and
/// where it stands on the right (an amber chip when that needs you).
struct SettingsRow: View {
    var title: LocalizedStringKey
    var caption: LocalizedStringKey? = nil
    /// A line under the name that is data, not words: an address, shown as it is and cut in the middle.
    var dataCaption: String? = nil
    var symbol: String
    var value: String? = nil
    var warns = false
    /// A next action offered by the destination, such as finishing setup.
    var valueIsAction = false
    /// A coloured dot before the value (the relay's state on External Agents).
    var dot: Color? = nil
    /// What ends the row in place of a value: a green tick for a thing that is done, an arrow for a row
    /// that leaves Poki (the system's own chevron ends the rows that open a page).
    var accessory: Accessory? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.startDesign) private var startDesign
    @ScaledMetric(relativeTo: .body) private var iconSpacing = SettingsRowMetrics.iconSpacing

    enum Accessory { case done, leaves }

    var body: some View {
        HStack(spacing: min(18, iconSpacing)) {
            SettingsIcon(symbol: symbol)
                .padding(.vertical, SettingsRowMetrics.iconLineInset)
            TitleValueLayout(inline: !typeSize.isAccessibilitySize, truncatesValue: !warns && !valueIsAction) {
                VStack(alignment: .leading, spacing: 2) {
                    titleText
                    // The start flow says it in the section's footer, and a row holds its title alone.
                    if let caption, startDesign == nil { Text(caption).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel)) }
                    if let dataCaption {
                        Text(verbatim: dataCaption).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                    }
                }
                if let value {
                    valueView(value)
                        .lineLimit(wrapsValueWhenStacked ? nil : 1)
                        .truncationMode(.tail)
                } else {
                    Color.clear.frame(width: 0, height: 0)
                }
                // Measured, never drawn: the title's width on one line.
                titleText.fixedSize().hidden().accessibilityHidden(true)
            }
            switch accessory {
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Tint.green).accessibilityLabel(Text("Done"))
            case .leaves:
                Image(systemName: "arrow.up.forward").font(.allo(.footnote, .semibold)).foregroundStyle(Color(.tertiaryLabel))
                    .accessibilityHidden(true)
            case nil: EmptyView()
            }
        }
    }

    private var titleText: some View {
        Text(title).font(.allo(.body)).foregroundStyle(Color(.label)).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
    }

    private var wrapsValueWhenStacked: Bool {
        typeSize.isAccessibilitySize && (warns || valueIsAction)
    }

    @ViewBuilder private func valueView(_ value: String) -> some View {
        if warns, startDesign != nil {
            Text(verbatim: value).font(.allo(.body)).foregroundStyle(Color(.systemOrange))
                .multilineTextAlignment(.leading)
        } else if warns {
            let pill = Text(verbatim: value).font(.allo(.footnote, .semibold)).foregroundStyle(Tint.amberInk)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 10).padding(.vertical, 4)
            if wrapsValueWhenStacked {
                pill.background(Tint.amberSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                pill.background(Tint.amberSoft, in: .capsule)
            }
        } else {
            HStack(spacing: 6) {
                if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
                Text(verbatim: value).font(.allo(startDesign == nil ? .subheadline : .body))
                    .foregroundStyle(valueIsAction ? Tint.blueText : Color(.secondaryLabel))
                    .multilineTextAlignment(.leading)
            }
        }
    }
}

/// The subpages' rows: a Label's symbol on the same round ground as the home page's rows, at the same
/// size, with the same gap, weight and height (`SettingsRow`), so every page under Settings draws its
/// rows one way.
struct SettingsLabelStyle: LabelStyle {
    @ScaledMetric(relativeTo: .body) private var iconSpacing = SettingsRowMetrics.iconSpacing

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: min(18, iconSpacing)) {
            SettingsLabelIcon { configuration.icon }
            configuration.title
        }
    }
}

/// A label with its symbol on the round ground, for rows where the system's own label style does not
/// reach (inside a Toggle, a LabeledContent or a NavigationLink, a List draws its labels its own way).
struct SettingsLabel<Title: View, Icon: View>: View {
    var title: Title
    var icon: Icon
    @ScaledMetric(relativeTo: .body) private var iconSpacing = SettingsRowMetrics.iconSpacing

    init(@ViewBuilder title: () -> Title, @ViewBuilder icon: () -> Icon) {
        self.title = title()
        self.icon = icon()
    }

    var body: some View {
        HStack(spacing: min(18, iconSpacing)) {
            SettingsLabelIcon { icon }
            title
        }
    }
}

extension SettingsLabel where Title == Text, Icon == Image {
    init(_ title: LocalizedStringKey, systemImage: String) {
        self.init(title: { Text(title) }, icon: { Image(systemName: systemImage) })
    }
}

private struct SettingsLabelIcon<Icon: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.startDesign) private var startDesign
    @ScaledMetric(relativeTo: .body) private var size = SettingsRowMetrics.iconSize
    @ScaledMetric(relativeTo: .body) private var glyph = SettingsRowMetrics.iconSize / 2
    @ViewBuilder var icon: Icon
    var body: some View {
        if let startDesign {
            StartIcon(design: startDesign) { icon }.opacity(isEnabled ? 1 : 0.4)
        } else {
            settingsIcon
        }
    }

    private var settingsIcon: some View {
        icon
            .font(.system(size: glyph * min(1, SettingsRowMetrics.maximumIconSize / size), weight: .semibold))
            .foregroundStyle(Tint.blueText)
            .frame(width: min(size, SettingsRowMetrics.maximumIconSize), height: min(size, SettingsRowMetrics.maximumIconSize))
            .background(Tint.blueSoft, in: .circle)
            // A row that can't be used yet (Add Agent before the relay) greys its icon too.
            .opacity(isEnabled ? 1 : 0.4)
            .padding(.vertical, SettingsRowMetrics.iconLineInset)
    }
}

private struct SettingsPageStyle: ViewModifier {
    @Environment(\.startDesign) private var startDesign

    func body(content: Content) -> some View {
        content
            .labelStyle(SettingsLabelStyle())
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background {
                if let startDesign { StartGround(design: startDesign) } else { HomeBackdrop(home: true, working: false, frozen: true) }
            }
            // The soft edge under the title on every settings page, the welcome's setup list included:
            // left to the system there, the large title collapsed into a nearly opaque band with a
            // straight line through the first card (the owner, Nov 20 2026).
            .softTopEdge()
    }
}

extension View {
    func settingsPage() -> some View { modifier(SettingsPageStyle()) }

    /// A section footer as the system draws it: footnote, secondary. The app sets Allo body text at
    /// its root (PokiApp), and an explicit environment font wins over List's own footer style, so
    /// without this every footer showed at body size (the owner, Nov 20 2026: far too big). A font or
    /// colour set inside a footer still wins over this one.
    func settingsFooter() -> some View {
        modifier(SettingsSectionWords(header: false))
    }

    /// A section header as iOS 26 draws it: body size, bold, secondary. Under the app's root Allo
    /// body font every header was Regular (the owner, Nov 20 2026: headers had no weight); set here,
    /// in Allo, a weight a header sets inside still wins.
    func settingsHeader() -> some View {
        modifier(SettingsSectionWords(header: true))
    }
}

/// A header's or footer's words: secondary on the settings pages, white on the start flow's blue.
private struct SettingsSectionWords: ViewModifier {
    var header: Bool
    @Environment(\.startDesign) private var startDesign

    func body(content: Content) -> some View {
        content
            .font(header ? .allo(.headline, .bold) : .allo(.footnote))
            .foregroundStyle(startDesign == nil ? Color(.secondaryLabel) : header ? StartGround.ink : StartGround.quietInk)
    }
}

/// A section's heading as the settings pages write it: in the words' own case.
struct SettingsHeader: View {
    var title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }
    var body: some View { Text(title).textCase(nil).settingsHeader() }
}

/// A capsule button: black for the action you reach for most (Pause), outlined for the rest.
struct SettingsPill: View {
    var title: LocalizedStringKey
    var symbol: String? = nil
    var prominent = false
    var chevron = false
    var action: () -> Void
    @ScaledMetric(relativeTo: .subheadline) private var height = 44.0
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol {
                    Image(systemName: symbol).font(.allo(.footnote, .bold))
                        .foregroundStyle(prominent ? Tint.onSolid : Tint.blueText)
                }
                Text(title).font(.allo(.subheadline, .semibold))
                    .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
                if chevron {
                    Image(systemName: "chevron.right").font(.allo(.caption, .bold)).foregroundStyle(Color(.tertiaryLabel))
                }
            }
            .foregroundStyle(prominent ? Tint.onSolid : Color(.label))
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: max(44, height))
            .background(prominent ? Tint.solid : Color(.secondarySystemGroupedBackground), in: .capsule)
            .overlay { if !prominent { Capsule().strokeBorder(Color(.separator).opacity(0.6), lineWidth: 1) } }
            .contentShape(.capsule)
        }
        .buttonStyle(PressedDimStyle())
    }
}

/// Choices share the grouped card surface, with a stronger outline for the active choice.
struct SettingsCardSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var selected: Bool? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: selected == nil ? 20 : 18, style: .continuous)
        let active = selected == true
        let border = selected == nil ? Color.primary.opacity(scheme == .dark ? 0.09 : 0.05) : Color(.separator).opacity(0.5)
        let fill = scheme == .dark ? Color(hex: 0x1A1E28).opacity(0.88) : Color.white.opacity(0.94)
        content
            .clipShape(shape)
            .background {
                shape.fill(fill)
                    .shadow(color: scheme == .dark ? .clear : (active ? Tint.blue.opacity(0.08) : Color.black.opacity(0.04)),
                            radius: active ? 14 : 12, y: active ? 4 : 2)
            }
            .overlay { shape.strokeBorder(active ? Tint.blueText.opacity(0.8) : border, lineWidth: active ? 1.5 : 1) }
    }
}

/// One choice among a few, as a card with a ring around the chosen one.
struct SettingsChoiceCard: View {
    var title: String
    var detail: String? = nil
    var selected: Bool
    var action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.allo(.callout, .semibold)).foregroundStyle(Color(.label))
                    if let detail {
                        Text(verbatim: detail).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.alloRounded(.title3))
                    .foregroundStyle(selected ? Tint.blueText : Color(.tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SettingsCardSurface(selected: selected))
            .contentShape(shape)
        }
        .buttonStyle(PressedDimStyle())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A row's words and its value: the title (subview 2, measured on one line and never drawn) stays
/// intact while the words (0) take the room the value (1) leaves. Standard values stay beside the
/// title on one line and truncate at the tail; warnings, actions, and accessibility sizes stack
/// under the words within the row width.
struct TitleValueLayout: Layout {
    var inline = true
    var truncatesValue = true
    var gap: CGFloat = 8

    private struct Plan {
        var inline: Bool
        var value: CGSize
        var valueProposalWidth: CGFloat?
        var words: CGSize
    }

    private func plan(_ width: CGFloat?, _ subviews: Subviews) -> Plan {
        let idealValue = subviews[1].sizeThatFits(.unspecified)
        let title = subviews[2].sizeThatFits(.unspecified)
        let room = width ?? .infinity

        guard idealValue.width > 0 else {
            let words = subviews[0].sizeThatFits(ProposedViewSize(width: room.isFinite ? room : nil, height: nil))
            return Plan(inline: inline, value: idealValue, valueProposalWidth: nil, words: words)
        }

        if inline {
            if title.width + gap + idealValue.width <= room {
                let wordsWidth = max(0, room - idealValue.width - gap)
                let words = subviews[0].sizeThatFits(ProposedViewSize(width: wordsWidth.isFinite ? wordsWidth : nil, height: nil))
                return Plan(inline: true, value: idealValue, valueProposalWidth: nil, words: words)
            }
            let available = room - title.width - gap
            if truncatesValue, room.isFinite, available > 0 {
                let fittedValue = subviews[1].sizeThatFits(ProposedViewSize(width: available, height: nil))
                if fittedValue.width <= available + 0.5 {
                    let wordsWidth = max(0, room - fittedValue.width - gap)
                    let words = subviews[0].sizeThatFits(ProposedViewSize(width: wordsWidth, height: nil))
                    return Plan(inline: true, value: fittedValue, valueProposalWidth: available, words: words)
                }
            }
        }

        let stackedWidth = room.isFinite ? room : nil
        let words = subviews[0].sizeThatFits(ProposedViewSize(width: stackedWidth, height: nil))
        let value = subviews[1].sizeThatFits(ProposedViewSize(width: stackedWidth, height: nil))
        return Plan(inline: false, value: value, valueProposalWidth: stackedWidth, words: words)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let p = plan(proposal.width, subviews)
        let height = p.inline ? max(p.words.height, p.value.height) : p.words.height + (p.value.height > 0 ? 2 + p.value.height : 0)
        let width = proposal.width ?? (p.inline ? p.words.width + (p.value.width > 0 ? gap + p.value.width : 0) : max(p.words.width, p.value.width))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let p = plan(bounds.width, subviews)
        subviews[2].place(at: bounds.origin, proposal: .zero)
        if p.inline {
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: p.words.width, height: nil))
            let valueProposal = p.valueProposalWidth.map { ProposedViewSize(width: $0, height: nil) } ?? .unspecified
            subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: valueProposal)
        } else {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + p.words.height + 2),
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
}
