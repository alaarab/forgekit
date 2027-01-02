#if canImport(SwiftUI)
import SwiftUI

/// Colours and type for the change views, in the app's own terms. Without one they follow
/// the `ForgeUITheme` around them.
public struct ForgeDiffTheme {
    public var text: Color
    public var secondary: Color
    public var dim: Color
    public var accent: Color
    public var added: Color
    public var removed: Color
    public var border: Color
    public var surface: Color
    public var raised: Color
    public var font: Font
    public var numberFont: Font
    /// Row and gutter fills; without one they are tints of `added` and `removed`.
    public var addedRow: Color?
    public var removedRow: Color?
    public var addedGutter: Color?
    public var removedGutter: Color?

    public init(text: Color, secondary: Color, dim: Color, accent: Color, added: Color, removed: Color,
                border: Color, surface: Color, raised: Color,
                font: Font = .system(.caption, design: .monospaced),
                numberFont: Font = .system(.caption2, design: .monospaced)) {
        self.text = text
        self.secondary = secondary
        self.dim = dim
        self.accent = accent
        self.added = added
        self.removed = removed
        self.border = border
        self.surface = surface
        self.raised = raised
        self.font = font
        self.numberFont = numberFont
    }

    init(_ theme: ForgeUITheme, _ scheme: ColorScheme) {
        let surface = theme.surface.resolve(scheme)
        let secondary = theme.secondaryText.resolve(scheme)
        self.init(text: theme.text.resolve(scheme), secondary: secondary, dim: secondary, accent: .accentColor,
                  added: theme.color(for: .indexed(2)).resolve(scheme),
                  removed: theme.color(for: .indexed(1)).resolve(scheme),
                  border: theme.divider.resolve(scheme), surface: surface, raised: surface,
                  font: theme.codeFont.font(monospaced: true), numberFont: theme.codeFont.font(monospaced: true))
        addedRow = theme.additionBackground.resolve(scheme)
        removedRow = theme.deletionBackground.resolve(scheme)
        addedGutter = theme.additionGutter.resolve(scheme)
        removedGutter = theme.deletionGutter.resolve(scheme)
    }

    /// A soft tint over an inserted or removed line, and a stronger one on what changed in it.
    func row(_ kind: ForgeDiffDocument.Kind) -> Color {
        switch kind {
        case .added: return addedRow ?? added.opacity(0.16)
        case .removed: return removedRow ?? removed.opacity(0.16)
        case .hunk: return accent.opacity(0.07)
        case .context, .header: return .clear
        }
    }

    public func inner(_ kind: ForgeDiffDocument.Kind) -> Color {
        kind == .added ? added.opacity(0.42) : removed.opacity(0.42)
    }

    /// Rounded only where a run starts and ends, so its rows read as one block.
    func gutterShape(_ kind: ForgeDiffDocument.Kind, runStart: Bool, runEnd: Bool) -> some View {
        let radius: CGFloat = 6
        let fill: Color = kind == .added ? addedGutter ?? added.opacity(0.28)
            : kind == .removed ? removedGutter ?? removed.opacity(0.28) : .clear
        return UnevenRoundedRectangle(topLeadingRadius: runStart ? radius : 0, bottomLeadingRadius: runEnd ? radius : 0,
                                      bottomTrailingRadius: runEnd ? radius : 0, topTrailingRadius: runStart ? radius : 0,
                                      style: .continuous)
            .fill(fill)
    }
}

private struct ForgeDiffThemeKey: EnvironmentKey {
    static let defaultValue: ForgeDiffTheme? = nil
}

extension EnvironmentValues {
    var forgeDiffTheme: ForgeDiffTheme? {
        get { self[ForgeDiffThemeKey.self] }
        set { self[ForgeDiffThemeKey.self] = newValue }
    }
}

/// The app's own change colours, or the ones that go with its `ForgeUITheme`.
@propertyWrapper
struct DiffThemed: DynamicProperty {
    @Environment(\.forgeDiffTheme) private var own
    @ScaledForgeTheme private var shared
    @Environment(\.colorScheme) private var scheme

    var wrappedValue: ForgeDiffTheme { own ?? ForgeDiffTheme(shared, scheme) }
}

public extension View {
    /// Applies an app's own colours to the change views below this view.
    func forgeDiffTheme(_ theme: ForgeDiffTheme) -> some View {
        environment(\.forgeDiffTheme, theme)
    }
}
#endif
