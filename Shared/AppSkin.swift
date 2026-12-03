import SwiftUI

// Native vector ornamentation shared by macOS and iOS; never decorates media pixels.
enum AppSkin {
    static let key = "appearance.skin"
    static let floatingLight = "floatingLight"
    static func victorian(_ value: String) -> Bool { value != "minimal" && value != floatingLight }
    static let choices: [(String, String)] = [("minimal","极简皮肤"),(floatingLight,"浮光"),("victorian","维多利亚花饰"),("spring","春天 · 网页同款绿色维多利亚风"),("tang","中国唐式"),("song","中国宋式"),("ming","中国明式"),("scifi","科幻式"),("gothic","哥特式"),("baroque","巴洛克式")]
    private static var selected: String { UserDefaults.standard.string(forKey: key) ?? "victorian" }
    static func colors(_ style: String) -> [Color] {
        switch style {
        case "spring": return [Color(red:0.969,green:0.973,blue:0.949), Color(red:0.929,green:0.949,blue:0.890), Color(red:0.545,green:0.643,blue:0.471), Color(red:0.141,green:0.353,blue:0.263)]
        case "tang": return [Color(red:1,green:0.96,blue:0.85), Color(red:0.96,green:0.86,blue:0.64), Color(red:0.68,green:0.39,blue:0.12), Color(red:0.53,green:0.12,blue:0.12)]
        case "song": return [Color(red:0.96,green:0.98,blue:0.93), Color(red:0.86,green:0.91,blue:0.84), Color(red:0.42,green:0.56,blue:0.45), Color(red:0.19,green:0.32,blue:0.27)]
        case "ming": return [Color(red:0.99,green:0.96,blue:0.88), Color(red:0.92,green:0.87,blue:0.76), Color(red:0.57,green:0.20,blue:0.17), Color(red:0.30,green:0.20,blue:0.16)]
        case "scifi": return [Color(red:0.94,green:0.98,blue:1), Color(red:0.81,green:0.91,blue:0.95), Color(red:0.12,green:0.51,blue:0.62), Color(red:0.08,green:0.24,blue:0.37)]
        case "gothic": return [Color(red:0.96,green:0.94,blue:0.98), Color(red:0.87,green:0.83,blue:0.91), Color(red:0.46,green:0.32,blue:0.52), Color(red:0.24,green:0.14,blue:0.30)]
        case "baroque": return [Color(red:1,green:0.97,blue:0.88), Color(red:0.96,green:0.86,blue:0.65), Color(red:0.66,green:0.43,blue:0.10), Color(red:0.35,green:0.23,blue:0.16)]
        default: return [Color(red:0.98,green:0.96,blue:0.91), Color(red:0.94,green:0.90,blue:0.81), Color(red:0.62,green:0.47,blue:0.25), Color(red:0.17,green:0.31,blue:0.27)]
        }
    }
    static var paper: Color { colors(selected)[0] }
    static var ivory: Color { colors(selected)[1] }
    static var brass: Color { colors(selected)[2] }
    static var ink: Color { colors(selected)[3] }
    static func ornament(_ style: String) -> String {
        switch style { case "tang": return "◌  云  ◌"; case "song": return "·  ❀  ·"; case "ming": return "回  ◇  回"; case "scifi": return "◇ ─ ◈ ─ ◇"; case "gothic": return "♧  ⟡  ♧"; case "baroque": return "❦  ◆  ❦"; default: return "❧  ❦  ❧" }
    }

}

enum FloatingLight {
    static let accent = Color(red: 0.35, green: 0.49, blue: 0.84)

    struct Canvas: View {
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            let dark = scheme == .dark
            Color(red: dark ? 0.13 : 0.84, green: dark ? 0.16 : 0.87, blue: dark ? 0.28 : 0.97)
                .overlay {
                    RadialGradient(colors: [dark ? Color(red: 0.36, green: 0.24, blue: 0.40)
                                                 : Color(red: 0.99, green: 0.88, blue: 0.88), .clear],
                                   center: .topLeading, startRadius: 20, endRadius: 610)
                }
                .overlay {
                    RadialGradient(colors: [dark ? Color(red: 0.13, green: 0.32, blue: 0.37)
                                                 : Color(red: 0.77, green: 0.90, blue: 0.94), .clear],
                                   center: .bottomTrailing, startRadius: 20, endRadius: 730)
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    struct Control: ButtonStyle {
        var prominent = false
        var selected = false
        var compact = false
        var danger = false
        func makeBody(configuration: Configuration) -> some View {
            ControlSurface(label: configuration.label, pressed: configuration.isPressed,
                           emphasized: selected || prominent, selected: selected,
                           compact: compact, danger: danger || configuration.role == .destructive)
        }
    }

    private struct ControlSurface<Label: View>: View {
        let label: Label
        let pressed: Bool
        let emphasized: Bool
        let selected: Bool
        let compact: Bool
        let danger: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 16)
            let color = danger ? Color.red : FloatingLight.accent
            label
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(danger ? Color.red : .primary)
                .padding(.horizontal, compact ? 0 : 13)
                .frame(minWidth: compact ? 34 : 0, minHeight: compact ? 34 : 40)
                .background {
                    ZStack {
                        if reduceTransparency {
                            shape.fill(scheme == .dark ? Color(red: 0.16, green: 0.19, blue: 0.27) : .white)
                        } else {
                            shape.fill(.thinMaterial)
                        }
                        shape.fill(color.opacity(emphasized ? 0.23 : 0.08))
                    }
                }
                .overlay {
                    shape.strokeBorder(selected ? color : Color.primary.opacity(0.12))
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .opacity(enabled ? (pressed ? 0.72 : 1) : 0.48)
                .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressed)
        }
    }

    struct DefaultButtons: ViewModifier {
        @AppStorage(AppSkin.key) private var skin = "victorian"

        @ViewBuilder func body(content: Content) -> some View {
            if skin == AppSkin.floatingLight { content.buttonStyle(Control()) }
            else { content }
        }
    }

    struct StyledButton<Fallback: PrimitiveButtonStyle>: ViewModifier {
        let fallback: Fallback
        let floating: Control
        @AppStorage(AppSkin.key) private var skin = "victorian"

        @ViewBuilder func body(content: Content) -> some View {
            if skin == AppSkin.floatingLight { content.buttonStyle(floating) }
            else { content.buttonStyle(fallback) }
        }
    }
}

extension View {
    func floatingLightButtons() -> some View { modifier(FloatingLight.DefaultButtons()) }

    func floatingLightButton<Fallback: PrimitiveButtonStyle>(
        _ fallback: Fallback, prominent: Bool = false, selected: Bool = false, compact: Bool = false
    ) -> some View {
        modifier(FloatingLight.StyledButton(fallback: fallback, floating: .init(prominent: prominent, selected: selected, compact: compact)))
    }

    @ViewBuilder func floatingLightSurface<S: InsettableShape>(in shape: S, enabled: Bool) -> some View {
        if enabled {
            if #available(macOS 26.0, iOS 26.0, *) {
                glassEffect(.clear, in: shape)
            } else {
                background(.regularMaterial, in: shape)
                    .overlay { shape.strokeBorder(.white.opacity(0.45)).allowsHitTesting(false) }
            }
        } else { self }
    }
}


enum AppAppearance {
    static func scheme(_ value: String) -> ColorScheme? {
        switch value {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }
}

struct AppColorSchemeSettings: View {
    @Binding var appearance: String
    @AppStorage(AppSkin.key) private var skin = "victorian"

    var body: some View {
        Section("外观") {
            Picker("深浅色", selection: $appearance) {
                Text("跟随系统").tag("system")
                Text("固定浅色").tag("light")
                Text("固定深色").tag("dark")
            }
            .pickerStyle(.segmented)
            .disabled(AppSkin.victorian(skin))
            if AppSkin.victorian(skin) {
                Text("装饰主题使用各自的浅色配色；深浅色设置适用于极简和浮光皮肤。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
