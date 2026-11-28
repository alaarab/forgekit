import DemoContent
import ForgeUI
import SwiftUI

@main
struct ReviewDemo: App {
    var body: some Scene {
        WindowGroup("Review Demo") {
            TabView {
                ForgeDiffView(diff: DemoContent.diff)
                    .tabItem { Label("Changes", systemImage: "arrow.left.arrow.right") }
                ForgeLogView(text: DemoContent.log)
                    .tabItem { Label("Build log", systemImage: "terminal") }
            }
            .forgeUITheme(theme)
            .frame(minWidth: 560, minHeight: 320)
        }
    }

    private var theme: ForgeUITheme {
        var theme = ForgeUITheme.default
        theme.codeFont = ForgeUIFont(size: 14)
        theme.additionBackground = ForgeUIColor(0xe3f5eb, dark: 0x103426)
        theme.tokenColors[.keyword] = ForgeUIColor(0x2456a6, dark: 0x92baff)
        theme.ansiPalette[6] = ForgeUIColor(0x2456a6, dark: 0x92baff)
        return theme
    }
}
