import Core
import SwiftUI
import TerminalUI

/// A terminal that fills the screen, with a bar to leave it by. Shown for a tmux session
/// or a login shell that the session chooser opened.
struct TerminalSessionView: View {
    /// The session's name, or what to call a shell.
    let name: String
    /// A tmux session goes on when the terminal is closed.
    let persists: Bool
    let notice: String?
    let controller: TerminalController
    let dismiss: () -> Void

    @State private var showsCopied = false
    #if DEBUG
    @State private var typedScript = false
    #endif

    /// A tmux session goes by its name: the pane's title is the host's name unless a
    /// program sets one. A shell has only the title its program sets.
    private var title: String {
        persists || controller.title.isEmpty ? name : controller.title
    }

    private var background: Color { Color(uiColor: UIColor(controller.theme.background)) }
    private var foreground: Color { Color(uiColor: UIColor(controller.theme.foreground)) }

    var body: some View {
        NavigationStack {
            TerminalSurface(controller)
                .padding(.horizontal, 4)
                .background(background.ignoresSafeArea())
                .overlay { status }
                .overlay(alignment: .top) {
                    if showsCopied {
                        Text("Copied")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.thinMaterial, in: Capsule())
                            .padding(.top, 8)
                            .transition(.opacity)
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(foreground.opacity(0.8))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(background)
                            .accessibilityIdentifier("terminal-notice")
                    }
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(background, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarColorScheme(.dark, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(persists ? "Detach" : "Close") { controller.close() }
                            .accessibilityIdentifier("terminal-leave")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        // The system's paste button: it reads the clipboard with no
                        // permission prompt, because the tap is the permission.
                        PasteButton(payloadType: String.self) { strings in
                            controller.paste(strings.joined(separator: "\n"))
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        .disabled(controller.state != .running)
                    }
                }
        }
        .tint(Color(uiColor: UIColor(MonokaiPro.yellow)))
        .onChange(of: controller.state) { _, state in
            // Left by the user: nothing to tell.
            if state == .ended(.closed) { dismiss() }
        }
        .onChange(of: controller.copies) {
            withAnimation { showsCopied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation { showsCopied = false }
            }
        }
        #if DEBUG
        .task(id: controller.state) {
            guard controller.state == .running, !typedScript, let line = Scripted.type else { return }
            typedScript = true
            try? await Task.sleep(for: .seconds(1))
            controller.send(Data((line + "\r").utf8))
        }
        #endif
    }

    /// What stands over the terminal while it is not running.
    @ViewBuilder private var status: some View {
        switch controller.state {
        case .waiting, .connecting:
            ProgressView(persists ? "Attaching…" : "Opening…")
                .tint(foreground)
                .foregroundStyle(foreground)
        case .running, .ended(.closed):
            EmptyView()
        case .failed(let message):
            ended("The terminal could not be opened.", detail: message)
        case .ended(.exited(let reason)):
            ended(persists ? "The session has ended." : "The shell has ended.", detail: reason)
        case .ended(.lost(let message)):
            ended("The terminal lost its connection.", detail: message)
        }
    }

    private func ended(_ headline: String, detail: String?) -> some View {
        VStack(spacing: 12) {
            Text(headline).font(.headline)
            if let detail, !detail.isEmpty {
                Text(detail).font(.footnote).multilineTextAlignment(.center)
            }
            Button("Close", action: dismiss)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("terminal-close")
        }
        .padding(20)
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding()
    }
}
