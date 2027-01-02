#if os(iOS)
import Core
import SwiftTerm
import SwiftUI
import UIKit

/// A terminal on screen: SwiftTerm's view, driven by a `TerminalController`.
public struct TerminalSurface: UIViewRepresentable {
    private let controller: TerminalController

    public init(_ controller: TerminalController) {
        self.controller = controller
    }

    public func makeUIView(context: Context) -> TerminalView {
        let font = UIFont.monospacedSystemFont(ofSize: controller.fontSize, weight: .regular)
        let view = PastingTerminalView(frame: .zero, font: font, options: TerminalOptions(scrollback: Self.scrollback))
        view.controller = controller
        view.terminalDelegate = controller.bridge
        view.apply(controller.theme)
        view.keyboardAppearance = .dark
        controller.attach(view)
        // The keyboard comes up with the terminal.
        DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        return view
    }

    public func updateUIView(_ view: TerminalView, context: Context) {}

    public static func dismantleUIView(_ view: TerminalView, coordinator: ()) {
        close(view)
    }

    /// Rows kept above the screen: the history a tmux snapshot brings, and room for
    /// what is written after it.
    private static let scrollback = 10_000

    /// The view gives up its renderer only when the GPU is idle; until then it says no.
    private static func close(_ view: TerminalView) {
        guard !view.updateUiClosed() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { close(view) }
    }
}

/// Pastes through the controller: for a tmux pane, tmux knows whether the program wants
/// pasted text marked, and the engine may not (the mode is not part of a snapshot).
private final class PastingTerminalView: TerminalView {
    weak var controller: TerminalController?

    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string else { return }
        controller?.paste(text)
    }
}

extension TerminalView {
    func apply(_ theme: TerminalTheme) {
        nativeBackgroundColor = UIColor(theme.background)
        nativeForegroundColor = UIColor(theme.foreground)
        caretColor = UIColor(theme.cursor)
        selectedTextBackgroundColor = UIColor(theme.selection)
        installColors(theme.ansi.map { SwiftTerm.Color(red8: UInt16($0.red), green8: UInt16($0.green), blue8: UInt16($0.blue)) })
        // The layer paints the default background and the view draws text over it with
        // a clear backdrop. Not `backgroundColor`: UIKit would make the layer opaque for
        // an opaque colour, and what the view clears would then come out black.
        layer.backgroundColor = UIColor(theme.background).cgColor
    }
}

extension UIColor {
    public convenience init(_ color: RGBColor) {
        self.init(red: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
    }
}
#endif
