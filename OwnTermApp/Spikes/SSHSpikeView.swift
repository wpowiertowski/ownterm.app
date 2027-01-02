import BridgeKit
import Core
import SwiftUI
import TmuxKit
import UIKit

/// The M1 test screen: an SSH connection with a key or a password, a shell in a terminal
/// shown as plain text, and the throughput measurement. See docs/SPIKES.md for the steps.
struct SSHSpikeView: View {
    @State private var model = SSHSpikeModel()
    @State private var command = ""
    @State private var newSessionName = ""
    @State private var nodeState = ""
    @AppStorage("spike.m1.host") private var host = ""
    @AppStorage("spike.m1.user") private var user = ""
    @AppStorage("spike.m1.viaTailnet") private var viaTailnet = true
    @AppStorage("spike.m1.offerKey") private var offerKey = true

    var body: some View {
        List {
            // Once connected the sessions come first: they are what the connection is for.
            if case .connected = model.state {
                terminalSection
            }
            keySection
            connectionSection
            if case .connected = model.state {
                shellSection
            }
            logSection
        }
        .navigationTitle("M1: SSH session")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            #if DEBUG
            if Scripted.password != nil {
                await model.connect(host: host, user: user, viaTailnet: viaTailnet, offerKey: offerKey)
                if Scripted.terminal != nil {
                    model.openScriptedTerminal()
                    return
                }
                await model.measureThroughput()
                await model.testControlMode()
                if Scripted.installKey {
                    if model.key == nil { model.generateKey() }
                    await model.installKey()
                    await model.disconnect()
                    await model.connect(host: host, user: user, viaTailnet: viaTailnet, offerKey: true)
                }
                model.printTranscript()
            }
            #endif
            while !Task.isCancelled {
                nodeState = await TailnetSpike.status().state
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .alert("Trust this host?", isPresented: hostKeyPresented, presenting: model.hostKeyQuestion) { _ in
            Button("Trust for this connection") { model.answerHostKey(true) }
            Button("Cancel", role: .cancel) { model.answerHostKey(false) }
        } message: { question in
            Text("\(question.endpoint.description) presents the key\n\(question.key.type)\n\(question.key.fingerprint)\n\nCompare it with the server's own: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
        }
        .sheet(item: passwordPresented) { question in
            SSHPasswordSheet(question: question) { model.answerPassword($0) }
        }
        .sheet(item: challengePresented) { question in
            SSHChallengeSheet(question: question) { model.answerChallenge($0) }
        }
        .fullScreenCover(item: terminalPresented) { terminal in
            TerminalSessionView(name: terminal.name, persists: terminal.persists, notice: terminal.notice,
                                controller: terminal.controller) {
                Task { await model.terminalClosed() }
            }
        }
    }

    private var terminalPresented: Binding<SSHSpikeModel.TerminalPresentation?> {
        Binding(get: { model.terminal }, set: { if $0 == nil { Task { await model.terminalClosed() } } })
    }

    // A dialog that goes away without a choice is a refusal.
    private var hostKeyPresented: Binding<Bool> {
        Binding(get: { model.hostKeyQuestion != nil }, set: { if !$0 { model.answerHostKey(false) } })
    }

    private var passwordPresented: Binding<SSHSpikeModel.PasswordQuestion?> {
        Binding(get: { model.passwordQuestion }, set: { if $0 == nil { model.answerPassword(nil) } })
    }

    private var challengePresented: Binding<SSHSpikeModel.ChallengeQuestion?> {
        Binding(get: { model.challengeQuestion }, set: { if $0 == nil { model.answerChallenge(nil) } })
    }

    private var keySection: some View {
        Section {
            if let key = model.key {
                LabeledContent("Fingerprint") {
                    Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                }
                Text(key.authorizedKey)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                Button("Copy public key") { UIPasteboard.general.string = key.authorizedKey }
                ShareLink("Share public key", item: key.authorizedKey)
                Button(model.installingKey ? "Adding…" : "Add the key to the connected server") {
                    Task { await model.installKey() }
                }
                .disabled(!model.canInstallKey)
                Button("Delete key", role: .destructive) { model.deleteKey() }
                    .disabled(model.state != .idle)
            } else {
                Button("Generate a key") { model.generateKey() }
            }
        } header: {
            Text("Key")
        } footer: {
            Text("An Ed25519 key for this test screen. The private key stays in this device's Keychain. To use it, connect with a password and tap Add the key to the connected server: it adds the public key as a line to ~/.ssh/authorized_keys of the account you are logged in to, unless the key is already there, and changes no other line.")
        }
    }

    private var connectionSection: some View {
        Section {
            TextField("Host or host:port", text: $host)
                .keyboardType(.URL)
            TextField("User", text: $user)
            Toggle("Through the tailnet", isOn: $viaTailnet)
            if viaTailnet {
                LabeledContent("Tailscale node", value: nodeState.isEmpty ? "…" : nodeState)
            }
            Toggle("Offer the key", isOn: $offerKey)
                .disabled(model.key == nil)
            switch model.state {
            case .idle:
                Button("Connect") {
                    Task { await model.connect(host: host, user: user, viaTailnet: viaTailnet, offerKey: offerKey) }
                }
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || user.isEmpty)
            case .connecting:
                HStack {
                    ProgressView()
                    Text("Connecting…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { Task { await model.disconnect() } }
                }
            case .connected(let serverVersion):
                LabeledContent("Server", value: serverVersion)
                Button("Disconnect", role: .destructive) { Task { await model.disconnect() } }
            }
        } header: {
            Text("Connection")
        } footer: {
            Text("Through the tailnet needs the node running: start it on the S1 screen. With no key offered, or if the server refuses it, the server asks for a password.")
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    /// The session chooser: the server's tmux sessions, a new one, or a shell without tmux.
    private var terminalSection: some View {
        Section {
            switch model.tmux {
            case .missing:
                Text("No tmux was found on this server.")
                    .foregroundStyle(.secondary)
            case .found(_, _, let sessions):
                ForEach(sessions) { session in
                    Button {
                        model.openTerminal(.attach(session))
                    } label: {
                        SessionRow(session: session)
                    }
                    .accessibilityIdentifier("session-\(session.name)")
                }
                HStack {
                    TextField(model.suggestedName, text: $newSessionName)
                        .accessibilityIdentifier("new-session-name")
                    Button("New session") {
                        model.openTerminal(.create(name: newSessionName.isEmpty ? model.suggestedName : newSessionName))
                        newSessionName = ""
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.problem(inSessionName: newSessionName) != nil)
                    .accessibilityIdentifier("new-session")
                }
                if let problem = model.problem(inSessionName: newSessionName) {
                    Text(Self.text(for: problem))
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            Button("Open a login shell") { model.openTerminal(.shell) }
                .accessibilityIdentifier("login-shell")
        } header: {
            Text("Terminal")
        } footer: {
            switch model.tmux {
            case .missing:
                Text("A login shell ends when the connection drops.")
            case .found(_, let version, _):
                Text("tmux \(version.text). A session keeps running when you detach or the connection drops. Leave the name empty to use the suggested one.")
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    private static func text(for problem: SessionName.Problem) -> String {
        switch problem {
        case .empty: "Enter a name."
        case .reservedCharacter: "A name cannot contain . : # $ or \\"
        case .firstCharacter: "A name starts with a letter or a digit."
        case .unprintable: "A name cannot contain control characters or end with a space."
        case .tooLong: "A name has at most \(SessionName.lengthLimit) characters."
        case .taken: "A session with this name exists. Pick it from the list to attach."
        }
    }

    private var shellSection: some View {
        Section {
            ScrollView {
                Text(model.transcript.isEmpty ? " " : model.transcript)
                    .font(.caption2.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 240)
            .defaultScrollAnchor(.bottom)
            .accessibilityIdentifier("shell-output")

            CommandField(text: $command) {
                let line = command
                command = ""
                Task { await model.send(line + "\n") }
            }
            HStack {
                Button("Esc") { Task { await model.send("\u{1B}") } }
                Spacer()
                Button("Ctrl-C") { Task { await model.send("\u{03}") } }
                Spacer()
                Button("Ctrl-D") { Task { await model.send("\u{04}") } }
                Spacer()
                Button("Tab") {
                    // What is typed goes to the shell with the tab, so it leaves the field.
                    let line = command
                    command = ""
                    Task { await model.send(line + "\t") }
                }
            }
            .buttonStyle(.borderless)
            Button(model.measuring ? "Measuring…" : "Measure throughput (50 MB)") {
                Task { await model.measureThroughput() }
            }
            .disabled(model.measuring)
            Button(model.testingControlMode ? "Testing…" : "Test tmux control mode") {
                Task { await model.testControlMode() }
            }
            .disabled(!model.canTestControlMode)
        } header: {
            Text("Shell")
        } footer: {
            Text("A login shell in an 80 by 24 terminal, shown as plain text: full-screen programs will not draw. The terminal view comes with milestone M2. The tmux test makes a session named ownterm-test-… on the server, types one command into it and removes it.")
        }
    }

    private var logSection: some View {
        Section {
            ForEach(model.log.reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.time.formatted(date: .omitted, time: .standard))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(entry.text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
        } header: {
            HStack {
                Text("Log")
                Spacer()
                ShareLink(item: model.logText) { Text("Share") }
                    .disabled(model.log.isEmpty)
                Button("Clear") { model.clearLog() }
                    .disabled(model.log.isEmpty)
            }
        } footer: {
            Text("Newest first. Lines starting with RESULT are measurements. No password, key or shell output is logged.")
        }
    }
}

/// The command line of the shell section. A UIKit field, because the keyboard's smart
/// punctuation has to be off: it turns the straight quotes of a command into typographic
/// ones, which a shell takes as ordinary characters, and two hyphens into a dash. SwiftUI's
/// `TextField` has no switch for it. Return sends the line and keeps the keyboard up.
/// One tmux session in the chooser.
private struct SessionRow: View {
    let session: TmuxSession

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Label colours, not the button's tint: the yellow is hard to read on white.
            Text(SessionName.display(session.name))
                .foregroundStyle(Color.primary)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(Color.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var detail: String {
        let windows = session.windows == 1 ? "1 window" : "\(session.windows) windows"
        let attached = session.attachedClients == 0 ? "not attached" : "attached elsewhere"
        let used = session.lastActivity.formatted(.relative(presentation: .named))
        return "\(windows) · \(attached) · used \(used)"
    }
}

private struct CommandField: UIViewRepresentable {
    @Binding var text: String
    let send: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = "Command"
        field.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular))
        field.adjustsFontForContentSizeCategory = true
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.returnKeyType = .send
        field.accessibilityIdentifier = "shell-command"
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        // The row gives the width, whatever the length of the text.
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: CommandField

        init(_ parent: CommandField) {
            self.parent = parent
        }

        @objc func changed(_ field: UITextField) {
            parent.text = field.text ?? ""
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            parent.send()
            return false
        }
    }
}

/// The password sheet of section 4.5, for a real login.
private struct SSHPasswordSheet: View {
    let question: SSHSpikeModel.PasswordQuestion
    let answer: (String?) -> Void

    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server", value: "\(question.user)@\(question.endpoint.description)")
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($focused)
                        .onSubmit(connect)
                } footer: {
                    Text(question.attempt > 1
                         ? "The server did not accept the password. Attempt \(question.attempt) of 3."
                         : "Tap the key above the keyboard, or Passwords, to fill a saved password.")
                }
            }
            .navigationTitle("Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { answer(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: connect).disabled(password.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func connect() {
        guard !password.isEmpty else { return }
        answer(password)
    }
}

/// A keyboard-interactive challenge: one field for each of the server's questions.
private struct SSHChallengeSheet: View {
    let question: SSHSpikeModel.ChallengeQuestion
    let answer: ([String]?) -> Void

    @State private var answers: [String]

    init(question: SSHSpikeModel.ChallengeQuestion, answer: @escaping ([String]?) -> Void) {
        self.question = question
        self.answer = answer
        _answers = State(initialValue: Array(repeating: "", count: question.challenge.prompts.count))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server", value: "\(question.user)@\(question.endpoint.description)")
                    ForEach(question.challenge.prompts.indices, id: \.self) { index in
                        let prompt = question.challenge.prompts[index]
                        if prompt.echo {
                            TextField(prompt.text, text: $answers[index])
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField(prompt.text, text: $answers[index])
                        }
                    }
                } header: {
                    Text(question.challenge.name)
                } footer: {
                    Text(question.challenge.instruction)
                }
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { answer(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { answer(answers) }
                }
            }
        }
    }
}
