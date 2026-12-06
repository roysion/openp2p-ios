import SwiftUI

/// Visual language: deep navy background, glass cards, one accent per state.
/// Everything is defined here so screens never hard-code a colour.
enum Theme {
    // Palette
    static let bgTop = Color(red: 0.039, green: 0.055, blue: 0.106)      // #0A0E1B
    static let bgBottom = Color(red: 0.067, green: 0.086, blue: 0.157)   // #111628
    static let cardFill = Color.white.opacity(0.055)
    static let cardStroke = Color.white.opacity(0.09)
    static let cardStrokeStrong = Color.white.opacity(0.16)

    static let accent = Color(red: 0.42, green: 0.60, blue: 1.0)          // #6B99FF
    static let accentSoft = Color(red: 0.36, green: 0.85, blue: 0.75)     // teal
    static let online = Color(red: 0.20, green: 0.83, blue: 0.60)         // #34D399
    static let relay = Color(red: 0.98, green: 0.75, blue: 0.31)          // #FABF50
    static let offline = Color(red: 0.55, green: 0.58, blue: 0.66)
    static let danger = Color(red: 0.97, green: 0.44, blue: 0.44)

    static let monoFont = Font.system(size: 13, weight: .medium, design: .monospaced)

    static var background: some View {
        ZStack {
            LinearGradient(colors: [bgTop, bgBottom], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [accent.opacity(0.22), .clear],
                           center: .init(x: 0.15, y: -0.05),
                           startRadius: 8, endRadius: 420)
            RadialGradient(colors: [accentSoft.opacity(0.14), .clear],
                           center: .init(x: 0.95, y: 0.35),
                           startRadius: 8, endRadius: 380)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Cards

struct GlassCard: ViewModifier {
    var padding: CGFloat = 16
    var radius: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 18, x: 0, y: 10)
    }
}

extension View {
    func glassCard(padding: CGFloat = 16, radius: CGFloat = 20) -> some View {
        modifier(GlassCard(padding: padding, radius: radius))
    }

    /// Standard screen chrome: dark background plus room for the tab bar.
    func screenBackground() -> some View {
        background(Theme.background)
    }
}

// MARK: - Reusable atoms

struct StatusDot: View {
    var color: Color
    var pulsing: Bool = false

    @State private var animate = false

    var body: some View {
        ZStack {
            if pulsing {
                Circle()
                    .fill(color.opacity(0.35))
                    .frame(width: 18, height: 18)
                    .scaleEffect(animate ? 1.25 : 0.8)
                    .opacity(animate ? 0.1 : 0.9)
                    .animation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true), value: animate)
            }
            Circle().fill(color).frame(width: 9, height: 9)
        }
        .onAppear { animate = true }
    }
}

struct StatusPill: View {
    var text: String
    var color: Color
    var pulsing: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color, pulsing: pulsing)
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.14)))
        .overlay(Capsule().strokeBorder(color.opacity(0.28), lineWidth: 1))
    }
}

struct MonoChip: View {
    var text: String
    var tint: Color = .white

    var body: some View {
        Text(text)
            .font(Theme.monoFont)
            .foregroundStyle(tint.opacity(0.92))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.white.opacity(0.07))
            )
            .textSelection(.enabled)
    }
}

struct StatTile: View {
    var title: String
    var value: String
    var caption: String?
    var tint: Color = .white

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let caption {
                Text(caption)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
    }
}

struct SectionHeader: View {
    var title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(.white.opacity(0.45))
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .padding(.horizontal, 4)
    }
}

struct EmptyState: View {
    var icon: String
    var title: String
    var message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.accent.opacity(0.8))
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 20)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = Theme.accent
    var filled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(filled ? Color.black.opacity(0.85) : tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                Capsule().fill(filled ? tint : Color.white.opacity(0.06))
            )
            .overlay(
                Capsule().strokeBorder(filled ? .clear : tint.opacity(0.35), lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct ProtocolBadge: View {
    var name: String

    var body: some View {
        Text(name.uppercased())
            .font(.system(size: 10, weight: .heavy))
            .tracking(0.6)
            .foregroundStyle(name.lowercased() == "udp" ? Theme.relay : Theme.accentSoft)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill((name.lowercased() == "udp" ? Theme.relay : Theme.accentSoft).opacity(0.16))
            )
    }
}

/// Horizontal chip list with a delete affordance, used for SSID lists.
struct FlowChips: View {
    var items: [String]
    var onRemove: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 6) {
                        Text(item)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                        Button {
                            onRemove(item)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                }
            }
        }
    }
}