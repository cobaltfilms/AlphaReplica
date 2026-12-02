import SwiftUI
import AppKit

/// The Alpha "console" chrome (AlphaConsole `k.css`), with Replica's violet accent.
/// Dark only. Colour carries meaning: destination kind (hue) and verdict (green/amber/red).
enum Theme {
    static func rgb(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    static let accent = rgb(0xA48CFF)
    static let accentInk = rgb(0x150C2E)

    static let b0 = rgb(0x080808), b1 = rgb(0x131313), b2 = rgb(0x1A1A1A), b3 = rgb(0x212121), b4 = rgb(0x2A2A2A)
    static let line = rgb(0x0A0A0A)
    static let hairline = Color.white.opacity(0.045)
    static let t1 = rgb(0xE8E8E8), t2 = rgb(0xA2A2A2), t3 = rgb(0x6E6E6E)

    static let ok = rgb(0x3BD671), warn = rgb(0xFFB224), error = rgb(0xFF5247)

    static let raid = rgb(0x4A9EEB), nas = rgb(0x33C2C2), lto = rgb(0xF0943D), shuttle = rgb(0xB582ED), cloud = rgb(0xE683B8)

    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

extension View {
    /// The 1px inner highlight every raised console surface has.
    func raised(_ fill: Color = Theme.b3, radius: CGFloat = 8) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(fill)
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.black.opacity(0.6), lineWidth: 1))
                .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, radius / 2) }
        )
    }
}

// MARK: - Small components

/// Uppercase label with letter-spacing — section and panel captions.
struct Caps: View {
    let text: String
    var size: CGFloat = 9.5
    var color: Color = Theme.t3
    init(_ text: String, size: CGFloat = 9.5, color: Color = Theme.t3) { self.text = text; self.size = size; self.color = color }
    var body: some View {
        Text(text.uppercased()).font(.system(size: size, weight: .semibold)).tracking(size * 0.09).foregroundStyle(color)
    }
}

struct Pill: View {
    enum Style { case neutral, accent, ok, warn, error }
    let text: String
    var style: Style = .neutral
    var body: some View {
        let (fg, bg): (Color, Color) = {
            switch style {
            case .neutral: return (Theme.t2, Theme.rgb(0x2C2C2C))
            case .accent: return (Theme.accent, Theme.accent.opacity(0.16))
            case .ok: return (Theme.ok, Theme.ok.opacity(0.14))
            case .warn: return (Theme.warn, Theme.warn.opacity(0.14))
            case .error: return (Theme.error, Theme.error.opacity(0.14))
            }
        }()
        Text(text.uppercased()).font(.system(size: 9, weight: .semibold)).tracking(0.5)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .foregroundStyle(fg).background(RoundedRectangle(cornerRadius: 3).fill(bg))
    }
}

struct Chip: View {
    let text: String
    var accent = false
    var body: some View {
        Text(text).font(Theme.mono(10, .medium))
            .padding(.horizontal, 6).padding(.vertical, 4)
            .foregroundStyle(accent ? Theme.accent : Theme.t2)
            .background(RoundedRectangle(cornerRadius: 4).fill(accent ? Theme.accent.opacity(0.14) : Theme.rgb(0x2C2C2C)))
    }
}

/// 28px panel header with tabs (accent underline on the active one) and a mono note on the right.
struct PaneHeader: View {
    let tabs: [String]
    @Binding var selected: Int
    var note: String = ""
    var body: some View {
        HStack(spacing: 14) {
            ForEach(Array(tabs.enumerated()), id: \.offset) { i, t in
                Button { selected = i } label: {
                    Caps(t, size: 10, color: i == selected ? Theme.t1 : Theme.t3)
                        .frame(height: 28)
                        .overlay(alignment: .bottom) { if i == selected { Rectangle().fill(Theme.accent).frame(height: 2) } }
                }.buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Text(note).font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Theme.b3)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

struct SectionLabel: View {
    let title: String
    var note: String = ""
    var body: some View {
        HStack {
            Caps(title)
            Spacer()
            Text(note).font(Theme.mono(9.5)).foregroundStyle(Theme.t3)
        }
        .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 7)
    }
}

struct ConsoleButtonStyle: ButtonStyle {
    var primary = false
    var small = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 11 : 11.5, weight: primary ? .semibold : .regular))
            .padding(.horizontal, small ? 8 : 11)
            .frame(height: small ? 22 : 26)
            .foregroundStyle(primary ? Theme.accentInk : Theme.t1)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(primary ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(LinearGradient(colors: [Theme.rgb(0x333333), Theme.rgb(0x2A2A2A)], startPoint: .top, endPoint: .bottom)))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.black.opacity(0.8), lineWidth: 1))
            )
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

/// Thin capacity / progress bar.
struct Bar: View {
    var fraction: Double
    var color: Color
    var height: CGFloat = 4
    var striped = false
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: height / 2).fill(Theme.rgb(0x0F0F0F))
                RoundedRectangle(cornerRadius: height / 2)
                    .fill(color.opacity(striped ? 0.9 : 1))
                    .frame(width: max(0, min(1, fraction)) * g.size.width)
            }
        }
        .frame(height: height)
    }
}

struct LED: View {
    let label: String
    var color: Color = Theme.ok
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6).shadow(color: color.opacity(0.7), radius: 3)
            Text(label.uppercased()).font(.system(size: 9, weight: .semibold)).tracking(0.6).foregroundStyle(Theme.t3)
        }
    }
}
