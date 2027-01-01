import Testing
@testable import Core

@Test func rgbColorRoundTripsThroughHex() {
    let color = RGBColor(hex: 0x2D2A2E)
    #expect(color == RGBColor(red: 0x2D, green: 0x2A, blue: 0x2E))
    #expect(color.hex == 0x2D2A2E)
    #expect(color.description == "#2D2A2E")
    #expect(RGBColor(hex: 0x000A0B).description == "#000A0B")
    #expect(RGBColor(hex: 0xFF12_3456) == RGBColor(hex: 0x123456))
}

@Test func contrastRatioMatchesWCAGEndpoints() {
    let black = RGBColor(hex: 0x000000)
    let white = RGBColor(hex: 0xFFFFFF)
    #expect(abs(white.contrastRatio(against: black) - 21) < 0.001)
    #expect(abs(black.contrastRatio(against: white) - 21) < 0.001)
    #expect(white.contrastRatio(against: white) == 1)
}

@Test func themeNeedsSixteenANSIColors() {
    let color = RGBColor(hex: 0x123456)
    func theme(_ count: Int) -> TerminalTheme? {
        TerminalTheme(id: "t", name: "T", background: color, foreground: color, cursor: color,
                      selection: color, ansi: Array(repeating: color, count: count))
    }
    #expect(theme(16) != nil)
    #expect(theme(15) == nil)
    #expect(theme(17) == nil)
}

@Test func defaultThemeIsMonokaiPro() {
    let theme = TerminalTheme.default
    #expect(theme.id == "monokai-pro")
    #expect(theme.background.description == "#2D2A2E")
    #expect(theme.foreground.description == "#FCFCFA")
    #expect(theme.ansi.map(\.description) == [
        "#403E41", "#FF6188", "#A9DC76", "#FFD866", "#FC9867", "#AB9DF2", "#78DCE8", "#FCFCFA",
        "#727072", "#FF6188", "#A9DC76", "#FFD866", "#FC9867", "#AB9DF2", "#78DCE8", "#FCFCFA",
    ])
}

// Text in the theme's colours must be readable on its background. 4.5 is the WCAG AA
// threshold for body text. The two blacks are exempt: they are for backgrounds and dim text.
@Test func monokaiProTextColorsAreReadableOnItsBackground() {
    let theme = TerminalTheme.monokaiPro
    #expect(theme.foreground.contrastRatio(against: theme.background) >= 7)
    for index in theme.ansi.indices where index != 0 && index != 8 {
        let ratio = theme.ansi[index].contrastRatio(against: theme.background)
        #expect(ratio >= 4.5, "ANSI \(index) \(theme.ansi[index]) has contrast \(ratio)")
    }
    #expect(theme.foreground.contrastRatio(against: theme.selection) >= 4.5)
}
