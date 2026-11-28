#if canImport(SwiftUI)
import SwiftUI

private struct ForgeUIThemeKey: EnvironmentKey {
    static let defaultValue = ForgeUITheme.default
}

public extension EnvironmentValues {
    var forgeUITheme: ForgeUITheme {
        get { self[ForgeUIThemeKey.self] }
        set { self[ForgeUIThemeKey.self] = newValue }
    }
}

public extension View {
    /// Applies a theme to the ForgeUI views below this view.
    func forgeUITheme(_ theme: ForgeUITheme) -> some View {
        environment(\.forgeUITheme, theme)
    }
}

extension ForgeUIColor {
    func resolve(_ scheme: ColorScheme) -> Color {
        let value = scheme == .dark ? darkRGB ?? rgb : rgb
        return Color(.sRGB, red: Double((value >> 16) & 255) / 255,
                     green: Double((value >> 8) & 255) / 255,
                     blue: Double(value & 255) / 255, opacity: opacity)
    }
}

extension ForgeUIFont {
    func font(monospaced: Bool = false, bold: Bool = false, italic: Bool = false) -> Font {
        let resolved: Font.Weight
        switch weight {
        case .regular: resolved = .regular
        case .medium: resolved = .medium
        case .semibold: resolved = .semibold
        case .bold: resolved = .bold
        }
        let font = Font.system(size: size, weight: bold ? .bold : resolved,
                               design: monospaced ? .monospaced : .default)
        return italic ? font.italic() : font
    }
}
#endif
