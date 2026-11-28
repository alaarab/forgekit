/// An sRGB color with an optional dark-appearance variant.
public struct ForgeUIColor: Equatable, Sendable {
    public var rgb: UInt32
    public var darkRGB: UInt32?
    public var opacity: Double

    public init(_ rgb: UInt32, dark: UInt32? = nil, opacity: Double = 1) {
        self.rgb = rgb
        self.darkRGB = dark
        self.opacity = opacity
    }
}

/// Font sizes and weights shared by renderers.
public struct ForgeUIFont: Equatable, Sendable {
    public enum Weight: Sendable {
        case regular, medium, semibold, bold
    }

    public var size: Double
    public var weight: Weight

    public init(size: Double, weight: Weight = .regular) {
        self.size = size
        self.weight = weight
    }
}

/// Colors and typography used by all ForgeUI views. Start with the default
/// and override the values that should match your app.
public struct ForgeUITheme: Equatable, Sendable {
    public static let `default` = ForgeUITheme()

    public var text = ForgeUIColor(0x24292f, dark: 0xe6edf3)
    public var secondaryText = ForgeUIColor(0x57606a, dark: 0x9da7b3)
    public var surface = ForgeUIColor(0xf6f8fa, dark: 0x161b22)
    public var divider = ForgeUIColor(0xd0d7de, dark: 0x30363d)

    public var additionBackground = ForgeUIColor(0xeaf8ee, dark: 0x12261e)
    public var additionGutter = ForgeUIColor(0xcff0d8, dark: 0x1c392c)
    public var deletionBackground = ForgeUIColor(0xffeeed, dark: 0x301c21)
    public var deletionGutter = ForgeUIColor(0xffd9d6, dark: 0x49262c)

    public var tokenColors: [ForgeSyntaxHighlighter.Kind: ForgeUIColor] = [
        .keyword: ForgeUIColor(0xa32158, dark: 0xff91b8),
        .string: ForgeUIColor(0x086446, dark: 0x83d6ae),
        .number: ForgeUIColor(0x0550ae, dark: 0x88b9ff),
        .comment: ForgeUIColor(0x59636e, dark: 0x9da7b3),
        .type: ForgeUIColor(0x6639ba, dark: 0xc8a6ff),
        .punctuation: ForgeUIColor(0x42526a, dark: 0xb8c8dc),
    ]

    /// Terminal colors in ANSI order, from black through bright white.
    public var ansiPalette: [ForgeUIColor] = [
        ForgeUIColor(0x25292e, dark: 0x6e7681), ForgeUIColor(0xb42324, dark: 0xff7b72),
        ForgeUIColor(0x116b36, dark: 0x7ee787), ForgeUIColor(0x795700, dark: 0xe3b341),
        ForgeUIColor(0x1459ab, dark: 0x79c0ff), ForgeUIColor(0x8c368c, dark: 0xd2a8ff),
        ForgeUIColor(0x006774, dark: 0x76e3ea), ForgeUIColor(0x535f6b, dark: 0xd0d7de),
        ForgeUIColor(0x5e6874, dark: 0x8b949e), ForgeUIColor(0xc03336, dark: 0xffa198),
        ForgeUIColor(0x11703a, dark: 0xaff5b4), ForgeUIColor(0x886100, dark: 0xf8e3a1),
        ForgeUIColor(0x2166be, dark: 0xa5d6ff), ForgeUIColor(0x9b4d9e, dark: 0xe2c5ff),
        ForgeUIColor(0x027780, dark: 0xb3f0ff), ForgeUIColor(0x67717d, dark: 0xffffff),
    ]

    public var bodyFont = ForgeUIFont(size: 16)
    public var codeFont = ForgeUIFont(size: 13)
    public var headingFont = ForgeUIFont(size: 24, weight: .semibold)

    public init() {}

    /// Resolves terminal colors using the theme's palette and the xterm cube.
    public func color(for color: ForgeANSIParser.Color) -> ForgeUIColor {
        switch color {
        case let .rgb(red, green, blue):
            return Self.rgb(Int(red), Int(green), Int(blue))
        case .indexed(let byte):
            let index = Int(byte)
            if index < 16 {
                return index < ansiPalette.count ? ansiPalette[index] : Self.default.ansiPalette[index]
            }
            if index >= 232 {
                let gray = 8 + (index - 232) * 10
                return Self.rgb(gray, gray, gray)
            }
            let cube = [0, 95, 135, 175, 215, 255]
            let offset = index - 16
            return Self.rgb(cube[offset / 36], cube[(offset / 6) % 6], cube[offset % 6])
        }
    }

    private static func rgb(_ red: Int, _ green: Int, _ blue: Int) -> ForgeUIColor {
        ForgeUIColor(UInt32((red << 16) | (green << 8) | blue))
    }
}
