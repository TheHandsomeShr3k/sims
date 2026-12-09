import AppKit
import CoreText
import SwiftUI

@MainActor
enum SimsTheme {
    static let background = adaptive(0xF5F8E9, 0x142A30)
    static let surface = adaptive(0xFFFEF8, 0x203B43)
    static let sidebar = adaptive(0xE8F1DD, 0x19343B)
    static let ink = adaptive(0x173D4A, 0xE6F3E9)
    static let muted = adaptive(0x526E70, 0xB3C9C6)
    static let line = adaptive(0xA6BDB3, 0x4E7173)
    static let green = adaptive(0x235D3B, 0xB9ED91)
    static let onGreen = adaptive(0xFFFEF8, 0x173D4A)
    static let soft = adaptive(0xD7EFBA, 0x335943)
    static let warning = adaptive(0x805418, 0xF0CF91)
    static let warningSurface = adaptive(0xF6E8BC, 0x4B412C)
    static let edge = adaptive(0xA6BDB3, 0x0D2025)
    static let wave1 = adaptive(0xCBE7F3, 0x254C60)
    static let wave2 = adaptive(0xABD8CE, 0x387572)
    static let wave3 = adaptive(0xD1EAA6, 0x85B873)

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }

    private static let baloo: CGFont? = {
        guard let url = Bundle.main.resourceURL?.appending(path: "Brand/BobaBaloo2.ttf"),
              let provider = CGDataProvider(url: url as CFURL) else { return nil }
        return CGFont(provider)
    }()

    static func font(_ size: CGFloat, weight: Int = 600) -> Font {
        guard let baloo else { return .system(size: size, weight: weight >= 800 ? .bold : .medium, design: .rounded) }
        let attributes: [CFString: Any] = [kCTFontVariationAttribute: [NSNumber(value: 0x77676874): NSNumber(value: min(800, max(400, weight)))]]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return Font(CTFontCreateWithGraphicsFont(baloo, size * 1.06, nil, descriptor))
    }
}

struct SimsButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(SimsTheme.font(15, weight: 800))
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .foregroundStyle(primary ? SimsTheme.onGreen : SimsTheme.ink)
            .background(primary ? SimsTheme.green : SimsTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(primary ? SimsTheme.green : SimsTheme.line, lineWidth: 1.5))
            .background(RoundedRectangle(cornerRadius: 18).fill(SimsTheme.edge).offset(y: 2))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.48)
    }
}

private struct SimsPanelModifier: ViewModifier {
    let padding: CGFloat
    let radius: CGFloat
    func body(content: Content) -> some View {
        content.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SimsTheme.surface, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(SimsTheme.line, lineWidth: 1.5))
            .background(RoundedRectangle(cornerRadius: radius).fill(SimsTheme.edge).offset(y: 2))
    }
}

extension View {
    func simsPanel(padding: CGFloat = 22, radius: CGFloat = 24) -> some View {
        modifier(SimsPanelModifier(padding: padding, radius: radius))
    }
}

struct SimsPageHeader: View {
    let eyebrow: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(eyebrow).font(SimsTheme.font(13, weight: 700))
            Text(title).font(SimsTheme.font(34, weight: 800)).tracking(-0.6)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(SimsTheme.font(15)).foregroundStyle(SimsTheme.ink.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 650, alignment: .leading)
        }
        .foregroundStyle(SimsTheme.ink)
        .padding(.horizontal, 28).padding(.top, 28).padding(.bottom, 61)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .leading)
        .background(SimsTheme.wave1)
        .background(alignment: .bottom) { Color.clear }
        .overlay(alignment: .bottom) {
            ZStack {
                SimsWave(level: 0.20).fill(SimsTheme.wave2)
                SimsWave(level: 0.42).fill(SimsTheme.wave3)
                SimsWave(level: 0.65).fill(SimsTheme.background)
            }.frame(height: 54).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct SimsWave: Shape {
    let level: CGFloat
    func path(in rect: CGRect) -> Path {
        let y = rect.height * level
        var path = Path()
        path.move(to: CGPoint(x: 0, y: y))
        path.addCurve(to: CGPoint(x: rect.width * 0.52, y: y + 4),
                      control1: CGPoint(x: rect.width * 0.16, y: y - 10),
                      control2: CGPoint(x: rect.width * 0.30, y: y + 21))
        path.addCurve(to: CGPoint(x: rect.width, y: y - 8),
                      control1: CGPoint(x: rect.width * 0.76, y: y - 23),
                      control2: CGPoint(x: rect.width * 0.89, y: y - 19))
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.addLine(to: CGPoint(x: 0, y: rect.height))
        path.closeSubpath()
        return path
    }
}

struct SimsNotice: View {
    let title: String
    let message: String
    var symbol = "info.circle"
    var warning = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                .foregroundStyle(warning ? SimsTheme.warning : SimsTheme.green).padding(.top, 3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(SimsTheme.font(16, weight: 800))
                Text(message).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(warning ? SimsTheme.warningSurface : SimsTheme.sidebar, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct SimsWordmark: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Ellipse().fill(SimsTheme.wave1).frame(width: 157, height: 50).rotationEffect(.degrees(-4)).offset(y: 8)
            if let url = Bundle.main.resourceURL?.appending(path: "Brand/sims-wordmark-\(scheme == .dark ? "dark" : "light")@3x.png"),
               let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Text("sims.").font(.system(size: 44, weight: .black, design: .rounded)).foregroundStyle(SimsTheme.ink)
            }
        }.frame(width: 147, height: 72).accessibilityLabel("sims.")
    }
}
