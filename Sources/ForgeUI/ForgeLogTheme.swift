#if canImport(SwiftUI)
import SwiftUI

/// Colours and small type for the log reader, in the app's own terms. Without one the
/// reader follows the `ForgeUITheme` around it.
public struct ForgeLogTheme {
    public var page: Color
    public var header: Color
    public var control: Color
    public var line: Color
    public var text: Color
    public var secondary: Color
    public var muted: Color
    public var accent: Color
    public var failure: Color
    public var success: Color
    public var warning: Color
    public var magenta: Color
    public var cyan: Color
    public var smallFont: Font
    public var cornerRadius: CGFloat

    public init(page: Color, header: Color, control: Color, line: Color, text: Color, secondary: Color,
                muted: Color, accent: Color, failure: Color, success: Color, warning: Color,
                magenta: Color, cyan: Color, smallFont: Font = .system(.caption2, design: .monospaced),
                cornerRadius: CGFloat = 12) {
        self.page = page
        self.header = header
        self.control = control
        self.line = line
        self.text = text
        self.secondary = secondary
        self.muted = muted
        self.accent = accent
        self.failure = failure
        self.success = success
        self.warning = warning
        self.magenta = magenta
        self.cyan = cyan
        self.smallFont = smallFont
        self.cornerRadius = cornerRadius
    }

    init(_ theme: ForgeUITheme, _ scheme: ColorScheme) {
        func ansi(_ index: UInt8) -> Color { theme.color(for: .indexed(index)).resolve(scheme) }
        let surface = theme.surface.resolve(scheme)
        self.init(page: .clear, header: surface, control: surface, line: theme.divider.resolve(scheme),
                  text: theme.text.resolve(scheme), secondary: theme.secondaryText.resolve(scheme),
                  muted: theme.secondaryText.resolve(scheme), accent: .accentColor, failure: ansi(1),
                  success: ansi(2), warning: ansi(3), magenta: ansi(5), cyan: ansi(6), cornerRadius: 0)
    }

    /// ANSI roles on this page, so a red error stays red and stays readable.
    func color(_ color: ForgeLogColor) -> Color {
        switch color {
        case .defaultText, .brightWhite: return text
        case .black, .brightBlack: return muted
        case .red, .brightRed: return failure
        case .green, .brightGreen: return success
        case .yellow, .brightYellow: return warning
        case .blue, .brightBlue: return accent
        case .magenta, .brightMagenta: return magenta
        case .cyan, .brightCyan: return cyan
        case .white: return secondary
        }
    }
}

private struct ForgeLogThemeKey: EnvironmentKey {
    static let defaultValue: ForgeLogTheme? = nil
}

extension EnvironmentValues {
    var forgeLogTheme: ForgeLogTheme? {
        get { self[ForgeLogThemeKey.self] }
        set { self[ForgeLogThemeKey.self] = newValue }
    }
}

/// The app's own log colours, or the ones that go with its `ForgeUITheme`.
@propertyWrapper
struct LogThemed: DynamicProperty {
    @Environment(\.forgeLogTheme) private var own
    @Environment(\.forgeUITheme) private var shared
    @Environment(\.colorScheme) private var scheme

    var wrappedValue: ForgeLogTheme { own ?? ForgeLogTheme(shared, scheme) }
}

public extension View {
    /// Applies an app's own colours to the log readers below this view.
    func forgeLogTheme(_ theme: ForgeLogTheme) -> some View {
        environment(\.forgeLogTheme, theme)
    }
}
#endif
