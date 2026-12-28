import SwiftUI
import UIKit

/// The account: the phone's own ChatGPT sign-in and the OpenAI API key for transcription.
/// `changed` is called whenever either may have changed, so the status rows can follow.
struct DotAccountSection: View {
    var changed: () -> Void = {}
    @State private var signedIn = DotAuth.signedIn
    @State private var hasKey = OpenAITranscriber.hasKey
    @State private var code: DotAuth.DeviceCode?
    @State private var signIn: Task<Void, Never>?
    @State private var message = ""
    @State private var keyDraft = ""
    @State private var connection = ""

    var body: some View {
        Section {
            LabeledContent("ChatGPT", value: signedIn ? "signed in" : code == nil ? "signed out" : "waiting for approval")
            if let code {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. Open this page (here, or on any device where you are signed in to ChatGPT):")
                    Link(DotAuth.verification.absoluteString, destination: DotAuth.verification)
                    Text("2. Enter this one-time code (valid for 15 minutes):")
                    Text(code.userCode)
                        .font(.system(.title2, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Text("3. Come back to Dot Phone: it only notices the approval while it is open.")
                }
                .font(.footnote)
                Button("Copy code") { UIPasteboard.general.string = code.userCode }
                Button("Cancel sign-in", role: .destructive) { cancelSignIn() }
            } else if signedIn {
                Button("Check the connection to Dot") { checkConnection() }
                if !connection.isEmpty { Text(connection).font(.footnote) }
                Button("Sign out", role: .destructive) {
                    Task {
                        await DotAuth.shared.signOut()
                        connection = ""
                        refresh()
                    }
                }
            } else {
                Button("Sign in with ChatGPT") { startSignIn() }
            }
            if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.secondary) }

            LabeledContent("OpenAI key (for transcription)", value: hasKey ? "stored" : "missing")
            SecureField("Paste an OpenAI API key", text: $keyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(hasKey ? "Replace key" : "Save key") {
                OpenAITranscriber.setKey(keyDraft)
                keyDraft = ""
                refresh()
            }
            .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if hasKey {
                Button("Remove key", role: .destructive) {
                    OpenAITranscriber.setKey(nil)
                    refresh()
                }
            }

        } header: {
            Text("Account")
        } footer: {
            Text("The sign-in and the key stay in this phone’s Keychain. Transcription model: \(OpenAITranscriber.model).")
        }
        .onDisappear { signIn?.cancel() }
    }

    private func refresh() {
        signedIn = DotAuth.signedIn
        hasKey = OpenAITranscriber.hasKey
        changed()
    }

    private func startSignIn() {
        message = ""
        signIn = Task {
            do {
                let issued = try await DotAuth.shared.requestCode()
                code = issued
                try await DotAuth.shared.complete(issued)
                message = ""
            } catch is CancellationError {
                message = ""
            } catch {
                DotLog.line("auth.signIn", "FAILED message=\"\(DotError.message(error))\"")
                message = DotError.message(error)
            }
            code = nil
            signIn = nil
            refresh()
        }
    }

    private func cancelSignIn() {
        signIn?.cancel()
        DotLog.line("auth.signIn", "cancelled")
    }

    private func checkConnection() {
        connection = "Checking…"
        Task {
            do {
                let room = try await DotReal.dot.primary()
                DotLog.line("setup.connection", "ok (signed in, primary Dot found, room verified)")
                connection = "Connected to “\(room.name)”."
            } catch {
                DotLog.line("setup.connection", "FAILED message=\"\(DotError.message(error))\"")
                connection = DotError.message(error)
            }
            refresh()
        }
    }
}
