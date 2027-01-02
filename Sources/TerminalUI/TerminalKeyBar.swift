#if os(iOS)
import Core
import SwiftTerm
import UIKit

/// The row of keys above the keyboard: the keys a terminal needs and the iOS keyboard
/// does not have. Escape, Control and Tab carry the symbols of a Mac's keyboard.
///
/// The row scrolls sideways when it is wider than the screen.
final class TerminalKeyBar: UIInputView, UIInputViewAudioFeedback {
    private weak var terminal: TerminalView?
    private let theme: TerminalTheme
    private var controlKey: KeyButton?
    private var repeating: Task<Void, Never>?

    /// `terminal` takes the keys, and is where the paste key's text goes: it has to
    /// accept pasted strings (`pasteConfiguration`).
    init(terminal: TerminalView, theme: TerminalTheme) {
        self.terminal = terminal
        self.theme = theme
        let height: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? 44 : 50
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: height), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        // The keys are drawn for the dark keyboard the terminal asks for.
        overrideUserInterfaceStyle = .dark
        build()
        // The terminal lets go of Control after the key it was held for.
        NotificationCenter.default.addObserver(self, selector: #selector(controlReleased),
                                               name: .terminalViewControlModifierReset, object: terminal)
    }

    @objc private func controlReleased() {
        controlKey?.isSelected = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    var enableInputClicksWhenVisible: Bool { true }

    // MARK: - Keys

    private enum Key {
        case escape, control, tab
        case left, down, up, right
        case text(String)
        case hideKeyboard

        /// An SF Symbol's name. Those for Escape, Control and Tab are the symbols on a
        /// Mac's keyboard.
        var symbol: String? {
            switch self {
            case .escape: "escape"
            case .control: "control"
            case .tab: "arrow.right.to.line"
            case .left: "arrow.left"
            case .down: "arrow.down"
            case .up: "arrow.up"
            case .right: "arrow.right"
            case .text: nil
            case .hideKeyboard: "keyboard.chevron.compact.down"
            }
        }

        /// What VoiceOver says.
        var name: String {
            switch self {
            case .escape: "Escape"
            case .control: "Control"
            case .tab: "Tab"
            case .left: "Left arrow"
            case .down: "Down arrow"
            case .up: "Up arrow"
            case .right: "Right arrow"
            case .text("~"): "Tilde"
            case .text("|"): "Pipe"
            case .text("/"): "Slash"
            case .text("-"): "Hyphen"
            case .text(let text): text
            case .hideKeyboard: "Hide keyboard"
            }
        }

        var repeats: Bool {
            switch self {
            case .left, .down, .up, .right: true
            default: false
            }
        }
    }

    /// The keys before the paste key, and those after it. On a phone the row shows about
    /// nine keys, so the keys that the keyboard's own pages also have come last.
    private static let leading: [Key] = [.escape, .control, .tab, .left, .down, .up, .right]
    private static let trailing: [Key] = [.text("~"), .text("|"), .text("/"), .text("-"), .hideKeyboard]

    private func press(_ key: Key) {
        guard let terminal else { return }
        UIDevice.current.playInputClick()
        switch key {
        case .escape: terminal.send([0x1B])
        case .tab: terminal.send([0x09])
        case .control:
            terminal.controlModifier.toggle()
            controlKey?.isSelected = terminal.controlModifier
        // The terminal knows which arrows the program asked for.
        case .left: terminal.sendKeyLeft()
        case .down: terminal.sendKeyDown()
        case .up: terminal.sendKeyUp()
        case .right: terminal.sendKeyRight()
        // As if typed, so that a held Control applies to it.
        case .text(let text): terminal.insertText(text)
        case .hideKeyboard: _ = terminal.resignFirstResponder()
        }
    }

    // MARK: - Layout

    private static let keyWidth: CGFloat = 38
    private static let spacing: CGFloat = 6

    private func build() {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = Self.spacing
        row.distribution = .fillEqually
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)

        for key in Self.leading {
            let button = makeButton(for: key)
            if case .control = key { controlKey = button }
            row.addArrangedSubview(button)
        }
        row.addArrangedSubview(makePasteKey())
        for key in Self.trailing {
            row.addArrangedSubview(makeButton(for: key))
        }

        let content = scroll.contentLayoutGuide
        let frame = scroll.frameLayoutGuide
        let count = CGFloat(row.arrangedSubviews.count)
        // On a wide screen the keys share the width; on a narrow one they keep their
        // least width and the row scrolls.
        let fill = row.widthAnchor.constraint(equalTo: frame.widthAnchor, constant: -2 * Self.spacing)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.spacing),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.spacing),
            row.topAnchor.constraint(equalTo: content.topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5),
            row.heightAnchor.constraint(equalTo: frame.heightAnchor, constant: -10),
            row.widthAnchor.constraint(greaterThanOrEqualToConstant: count * Self.keyWidth + (count - 1) * Self.spacing),
            fill,
        ])
    }

    private func makeButton(for key: Key) -> KeyButton {
        let button = KeyButton(theme: theme)
        if let symbol = key.symbol {
            let size = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            button.setImage(UIImage(systemName: symbol, withConfiguration: size), for: .normal)
        } else if case .text(let text) = key {
            button.setTitle(text, for: .normal)
            button.titleLabel?.font = .monospacedSystemFont(ofSize: 18, weight: .regular)
        }
        button.accessibilityLabel = key.name
        button.accessibilityIdentifier = "key-\(key.name.lowercased().replacingOccurrences(of: " ", with: "-"))"
        if case .control = key { button.accessibilityTraits.insert(.toggleButton) }
        if key.repeats {
            button.addAction(UIAction { [weak self] _ in self?.startRepeating(key) }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.stopRepeating() },
                             for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        } else {
            button.addAction(UIAction { [weak self] _ in self?.press(key) }, for: .touchUpInside)
        }
        return button
    }

    /// The system's paste control: a tap on it is the permission to read the clipboard,
    /// so iOS does not ask.
    private func makePasteKey() -> UIView {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .fixed
        configuration.cornerRadius = KeyButton.cornerRadius
        configuration.baseBackgroundColor = KeyButton.fill
        configuration.baseForegroundColor = UIColor(theme.foreground)
        let control = UIPasteControl(configuration: configuration)
        control.target = terminal
        control.accessibilityIdentifier = "key-paste"
        return control
    }

    // MARK: - Held arrows

    /// An arrow that is held repeats, like a key of a keyboard.
    private func startRepeating(_ key: Key) {
        stopRepeating()
        press(key)
        repeating = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled {
                self?.press(key)
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func stopRepeating() {
        repeating?.cancel()
        repeating = nil
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopRepeating() }
    }
}

/// One key of the bar: a rounded key like the keyboard's own, which lights up in the
/// theme's yellow while it is held on (Control).
private final class KeyButton: UIButton {
    static let cornerRadius: CGFloat = 6
    /// Close to the dark keyboard's own keys. Opaque: the system's paste control, which
    /// sits in the row with the same colour, falls back to white for a see-through one.
    static let fill = UIColor(MonokaiPro.grey1)
    private static let pressed = UIColor(MonokaiPro.grey2)

    private let foreground: UIColor
    private let accent: UIColor
    private let onAccent: UIColor

    init(theme: TerminalTheme) {
        foreground = UIColor(theme.foreground)
        accent = UIColor(MonokaiPro.yellow)
        onAccent = UIColor(theme.background)
        super.init(frame: .zero)
        layer.cornerRadius = Self.cornerRadius
        layer.cornerCurve = .continuous
        setTitleColor(foreground, for: .normal)
        setTitleColor(onAccent, for: .selected)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var isHighlighted: Bool { didSet { refresh() } }
    override var isSelected: Bool { didSet { refresh() } }

    private func refresh() {
        backgroundColor = isSelected ? accent : isHighlighted ? Self.pressed : Self.fill
        tintColor = isSelected ? onAccent : foreground
    }
}
#endif
