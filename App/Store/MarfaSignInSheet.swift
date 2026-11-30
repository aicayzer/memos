import AppKit
import Marfa
import SwiftUI

/// Signing in to a Marfa: the address, then the server's own page in a browser, or a code typed on another device.
/// The same steps as Marfa for Mac's connect sheet.
struct MarfaSignInSheet: View {
    /// What the tick beside the address says about what is typed.
    private enum Check: Equatable {
        case checking, found, unanswered
    }

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var check: (address: String, result: Check)?
    @State private var working = false
    @State private var deviceSignIn: DeviceSignIn?
    @State private var error: String?
    @State private var signing: Task<Void, Never>?
    private let purpose: Purpose
    private let signedIn: (URL) -> Void

    init(address: String, purpose: Purpose, signedIn: @escaping (URL) -> Void) {
        _text = State(initialValue: address)
        self.purpose = purpose
        self.signedIn = signedIn
    }

    /// Signing in again keeps the address of the Marfa the memos are in.
    private var editable: Bool { purpose == .move }

    private var server: URL? { MarfaAccount.address(from: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Sign In to Marfa").font(.headline)
                if deviceSignIn == nil {
                    Text("Next, you sign in on its own page.").foregroundStyle(.secondary)
                } else {
                    Text("Approve this app with the code on another page.").foregroundStyle(.secondary)
                }
            }
            if let deviceSignIn {
                codeContent(deviceSignIn)
            } else {
                addressField
            }
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if deviceSignIn == nil {
                    Button("Sign In with a Code…") { begin(withCode: true) }
                        .disabled(working || server == nil)
                }
                Spacer()
                if working && deviceSignIn == nil { ProgressView().controlSize(.small) }
                Button("Cancel") { signing?.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working && deviceSignIn == nil)
                if deviceSignIn == nil {
                    Button("Continue") { begin(withCode: false) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working || server == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 400)
        .interactiveDismissDisabled(working)
        .task(id: working ? nil : text) { [address = working ? nil : text] in
            if let address { await checkAddress(address) }
        }
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Address").font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("Address", text: $text, prompt: Text("marfa.example"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                    .disabled(working || !editable)
                    .onSubmit { begin(withCode: false) }
                    .accessibilityIdentifier("MarfaAddress")
                tick
            }
        }
    }

    @ViewBuilder
    private var tick: some View {
        Group {
            if let check, check.address == text {
                switch check.result {
                case .checking:
                    ProgressView().controlSize(.mini)
                case .found:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        .accessibilityLabel("Marfa answers at this address")
                case .unanswered:
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        .help("Marfa isn't answering at this address.")
                        .accessibilityLabel("Marfa isn't answering at this address")
                }
            } else {
                Color.clear
            }
        }
        .frame(width: 16, height: 16)
    }

    private func codeContent(_ sign: DeviceSignIn) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(sign.userCode).font(.title.monospaced()).textSelection(.enabled)
            Link("Open \(sign.verificationURL.host() ?? "Marfa") to Enter the Code",
                 destination: sign.verificationURLComplete ?? sign.verificationURL)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for you to approve the sign-in…").foregroundStyle(.secondary)
            }
        }
    }

    private func checkAddress(_ address: String) async {
        guard let url = MarfaAccount.address(from: address) else { check = nil; return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        check = (address, .checking)
        let answered = await MarfaAccount.answers(at: url)
        guard !Task.isCancelled else { return }
        check = (address, answered ? .found : .unanswered)
    }

    /// What a sign-in is for: moving the memos into Marfa, or signing in again after Marfa refused the sign-in kept.
    enum Purpose {
        case move, again
    }

    /// How a sign-in goes: a code typed on another device, the server's page in a browser, or the sign-in already kept.
    enum Step: Equatable {
        case code, browser, kept
    }

    /// Signing in again never goes on with the sign-in kept, since Marfa refused it.
    static func step(withCode: Bool, purpose: Purpose, signedIn: () throws -> Bool) rethrows -> Step {
        if withCode { return .code }
        guard purpose == .move else { return .browser }
        return try signedIn() ? .kept : .browser
    }

    /// Signs in, or, when moving in, goes straight on when a sign-in that allows everything Memos asks for is already kept.
    private func begin(withCode: Bool) {
        guard let url = server, !working else { return }
        working = true
        error = nil
        signing = Task { @MainActor in
            defer {
                working = false
                deviceSignIn = nil
            }
            do {
                var credential: Credential?
                switch try Self.step(withCode: withCode, purpose: purpose, signedIn: { try MarfaAccount.isSignedIn(server: url) }) {
                case .code:
                    let sign = try await MarfaAccount.startDeviceSignIn(server: url)
                    deviceSignIn = sign
                    credential = try await sign.credential()
                case .browser:
                    credential = try await MarfaAccount.signIn(server: url)
                case .kept:
                    break
                }
                // The scopes the sign-in returned, not whatever the keychain holds.
                if let credential, !MarfaAccount.isGranted(credential) {
                    error = "Marfa allowed Memos less than it needs to keep your memos. Sign in again and allow everything Memos asks for."
                    return
                }
                dismiss()
                signedIn(url)
            } catch is CancellationError {
                return
            } catch {
                self.error = MarfaAccount.message(for: error)
            }
        }
    }
}
