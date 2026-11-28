import DemoContent
import ForgeUI
import SwiftUI

@main
struct BuildDemo: App {
    var body: some Scene {
        WindowGroup("Build Demo") {
            TabView {
                ForgeLogView(text: DemoContent.log)
                    .tabItem { Label("Output", systemImage: "terminal") }
                ForgeDiffView(diff: DemoContent.diff)
                    .tabItem { Label("Source changes", systemImage: "doc.text") }
            }
            .forgeUITheme(theme)
            .frame(minWidth: 560, minHeight: 320)
        }
    }

    private var theme: ForgeUITheme {
        var theme = ForgeUITheme.default
        theme.codeFont = ForgeUIFont(size: 16, weight: .medium)
        theme.additionBackground = ForgeUIColor(0xe9efff, dark: 0x17233d)
        theme.tokenColors[.keyword] = ForgeUIColor(0x893f13, dark: 0xffb07a)
        theme.ansiPalette[6] = ForgeUIColor(0x893f13, dark: 0xffb07a)
        return theme
    }
}
