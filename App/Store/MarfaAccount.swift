import AppKit
import AuthenticationServices
import Foundation
import Marfa

/// The person's sign-in to their Marfa, kept in the keychain under a service of this build's own, so a
/// development build never reads the installed app's sign-in.
enum MarfaAccount {
    private static var identifier: String { Bundle.main.bundleIdentifier ?? "com.withmarfa.memos" }

    /// The URL type `project.yml` claims for this build.
    static var redirect: URL { URL(string: "\(identifier):/signed-in")! }

    static func isSignInRedirect(_ url: URL) -> Bool { url.scheme == identifier && url.path() == redirect.path() }

    static var service: String { "\(identifier).marfa-sign-in" }

    private static func place(server: URL, type: String) -> MarfaPlace {
        MarfaPlace(server: server.absoluteString, type: type, tier: MarfaPlace.defaultTier, tags: MarfaPlace.defaultTags, store: "")
    }

    static func authorization(server: URL, type: String, keychain: Keychain = .system) throws -> Authorization {
        try Authorization(server: server, client: .init(name: "Little Memos", redirect: redirect, scopes: place(server: server, type: type).scopes),
                          keychain: keychain, service: service)
    }

    /// The kept sign-in, only when it approved every scope Memos asks for. One that approved fewer, or was made
    /// for another item type, counts as no sign-in, so the person is asked to sign in again.
    static func credential(server: URL, type: String, keychain: Keychain = .system) -> Credential? {
        guard let credential = try? authorization(server: server, type: type, keychain: keychain).credential(),
              place(server: server, type: type).isGranted(by: credential.scopes) else { return nil }
        return credential
    }

    /// `MARFA_API_URL` and `MARFA_API_KEY` stand in for a sign-in and keep the keychain out of the run.
    /// The test host reads no sign-in at all.
    static let connect: LibraryStore.Connector = { place in
        if let server = try Server.fromEnvironment() { return server }
        guard !AppDelegate.isTestHost, let url = URL(string: place.server),
              let credential = credential(server: url, type: place.type) else { return nil }
        return try? Server(url: url, credential: credential)
    }

    /// Whether a sign-in can be used without asking the person, from the environment or the keychain.
    static func isSignedIn(server: URL, type: String) -> Bool {
        if (try? Server.fromEnvironment()) != nil { return true }
        return credential(server: server, type: type) != nil
    }

    @MainActor
    static func signIn(server: URL, type: String) async throws {
        let anchor = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor()
        _ = try await authorization(server: server, type: type).signIn(presentingFrom: anchor)
    }

    static func startDeviceSignIn(server: URL, type: String) async throws -> DeviceSignIn {
        try await authorization(server: server, type: type).startDeviceSignIn()
    }

    static func signOut(server: URL, type: String) async throws {
        guard (try? Server.fromEnvironment()) == nil else { return }
        _ = try await authorization(server: server, type: type).signOut()
    }

    /// A sign-in error in words a person can act on.
    static func message(for error: any Error) -> String {
        if let error = error as? SignInError {
            switch error {
            case .canceled: return "Sign-in was canceled."
            case .denied: return "Marfa didn't allow Memos to sign in."
            case .expired: return "The sign-in code expired. Try again."
            case .notAServer: return "That address isn't a Marfa server."
            default: return error.description
            }
        }
        return error.localizedDescription
    }
}

extension LibraryStore {
    /// The one store the app, Spotlight and the App Intents share in this process.
    static let shared: LibraryStore = {
        if AppDelegate.isTestHost {
            return LibraryStore(fileURL: AppDelegate.testHostFolder.appending(path: "store.json"))
        }
        do { return try LibraryStore.inApplicationSupport(connect: MarfaAccount.connect) }
        catch { fatalError("memo store unavailable: \(error)") }
    }()
}
