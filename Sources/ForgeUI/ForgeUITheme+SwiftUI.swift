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

/// Resolve point sizes once for each view so text, attributed spans and
/// calculated widths such as diff gutters all use the same metrics.
@propertyWrapper
struct ScaledForgeTheme: DynamicProperty {
    @Environment(\.forgeUITheme) private var base
    @ScaledMetric(relativeTo: .body) private var bodySize: Double = 16
    @ScaledMetric(relativeTo: .footnote) private var codeSize: Double = 13
    @ScaledMetric(relativeTo: .title2) private var headingSize: Double = 24

    var wrappedValue: ForgeUITheme {
        var theme = base
        theme.bodyFont.size *= bodySize / 16
        theme.codeFont.size *= codeSize / 13
        theme.headingFont.size *= headingSize / 24
        return theme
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
