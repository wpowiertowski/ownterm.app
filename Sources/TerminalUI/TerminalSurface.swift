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

    public func makeUIView(context: Context) -> TerminalContainerView {
        let font = UIFont.monospacedSystemFont(ofSize: controller.fontSize, weight: .regular)
        let options = TerminalOptions(cols: Self.firstSize.columns, rows: Self.firstSize.rows, scrollback: Self.scrollback)
        let view = PastingTerminalView(frame: .zero, font: font, options: options)
        view.controller = controller
        view.terminalDelegate = controller.bridge
        view.apply(controller.theme)
        view.keyboardAppearance = .dark
        view.pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        view.inputAccessoryView = TerminalKeyBar(terminal: view, theme: controller.theme)
        controller.attach(view)
        // The keyboard comes up with the terminal.
        DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        return TerminalContainerView(terminal: view) { [controller] in
            controller.engineRows ?? Self.firstSize.rows
        }
    }

    public func updateUIView(_ view: TerminalContainerView, context: Context) {}

    public static func dismantleUIView(_ view: TerminalContainerView, coordinator: ()) {
        close(view.terminal)
    }

    /// The engine's size until the view is laid out.
    private static let firstSize = TerminalSize(columns: 80, rows: 24)!

    /// Rows kept above the screen: the history a tmux snapshot brings, and room for
    /// what is written after it.
    private static let scrollback = 10_000

    /// The view gives up its renderer only when the GPU is idle; until then it says no.
    private static func close(_ view: TerminalView) {
        guard !view.updateUiClosed() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { close(view) }
    }
}

/// Keeps the terminal at a whole number of rows. SwiftTerm's view draws the rows that fit
/// its frame, and with part of a row left over it puts the last row under the keyboard.
public final class TerminalContainerView: UIView {
    let terminal: TerminalView
    /// The rows the terminal's engine has now.
    private let engineRows: () -> Int

    init(terminal: TerminalView, engineRows: @escaping () -> Int) {
        self.terminal = terminal
        self.engineRows = engineRows
        super.init(frame: .zero)
        addSubview(terminal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        // The frame that holds the engine's rows gives the height of one row.
        let row = terminal.getOptimalFrameSize().height / CGFloat(max(engineRows(), 1))
        var frame = bounds
        if row > 0, bounds.height >= row {
            let fitting = floor((bounds.height + 0.01) / row)
            // A pixel more than the rows need, so that rounding never costs a row.
            let pixel = 1 / max(window?.screen.scale ?? traitCollection.displayScale, 1)
            frame.size.height = min(bounds.height, fitting * row + pixel)
        }
        if terminal.frame != frame { terminal.frame = frame }
    }
}

/// Pastes through the controller: for a tmux pane, tmux knows whether the program wants
/// pasted text marked, and the engine may not (the mode is not part of a snapshot).
private final class PastingTerminalView: TerminalView {
    weak var controller: TerminalController?

    /// The edit menu's Paste, and Command-V.
    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string else { return }
        controller?.paste(text)
    }

    /// The key bar's paste key: the system hands over what is on the clipboard.
    override func paste(itemProviders: [NSItemProvider]) {
        guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
        _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
            guard let text = object as? String else { return }
            Task { @MainActor in self?.controller?.paste(text) }
        }
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        itemProviders.contains { $0.canLoadObject(ofClass: NSString.self) }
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
