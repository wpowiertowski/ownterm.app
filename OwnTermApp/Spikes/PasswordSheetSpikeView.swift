import SwiftUI

/// Spike S3 (docs/ARCHITECTURE.md, Appendix A): can a password saved in Apple Passwords
/// under an SSH host's name be filled into a sheet in an app with no associated domains?
///
/// The password itself is never shown or stored: the spike only needs to know that a fill
/// arrived.
struct PasswordSheetSpikeView: View {
    @State private var user = "ownterm"
    @State private var host = "example.com"
    @State private var showingSheet = false
    @State private var outcomes: [String] = []

    var body: some View {
        List {
            Section {
                TextField("User", text: $user)
                TextField("Host", text: $host)
                Button("Show password sheet") { showingSheet = true }
            } header: {
                Text("Prompt")
            } footer: {
                Text("Use the user and host of an entry you created in the Passwords app. See docs/SPIKES.md for the cases to try.")
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

            Section("Outcomes") {
                if outcomes.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                ForEach(outcomes.indices.reversed(), id: \.self) { index in
                    Text(outcomes[index]).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("S3: Password AutoFill")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingSheet) {
            PasswordSheet(user: user, host: host) { outcome in
                outcomes.append("\(Date.now.formatted(date: .omitted, time: .standard))  \(user)@\(host): \(outcome)")
            }
        }
    }
}

/// The sheet of section 4.5, option A: a read-only user and host line and a secure field.
private struct PasswordSheet: View {
    let user: String
    let host: String
    let report: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var changes = 0
    @State private var largestStep = 0
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server", value: "\(user)@\(host)")
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($focused)
                        .onChange(of: password) { old, new in
                            changes += 1
                            largestStep = max(largestStep, new.count - old.count)
                        }
                        .onSubmit(connect)
                } footer: {
                    Text("Tap the key above the keyboard, or Passwords, to fill a saved password. When iOS asks, choose Use & Add App: the entry is then offered here next time.")
                }
            }
            .navigationTitle("Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        report("cancelled")
                        dismiss()
                    }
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
        // A fill arrives as one change of many characters; typing arrives one at a time.
        let how = largestStep > 1 ? "filled or pasted (\(largestStep) characters at once)" : "typed"
        report("\(password.count) characters, \(how), \(changes) changes")
        dismiss()
    }
}
