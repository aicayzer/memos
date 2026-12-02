import AppKit
import AuthenticationServices
import Foundation
import Marfa
import MarfaAPI

/// The person's sign-in to their Marfa, kept in the keychain under a service of this build's own, so a
/// development build never reads the installed app's sign-in.
enum MarfaAccount {
    private static var identifier: String { Bundle.main.bundleIdentifier ?? "com.withmarfa.memos" }

    /// The URL type `project.yml` claims for this build.
    static var redirect: URL { URL(string: "\(identifier):/signed-in")! }

    static func isSignInRedirect(_ url: URL) -> Bool { url.scheme == identifier && url.path() == redirect.path() }

    static var service: String { "\(identifier).marfa-sign-in" }

    private static func place(server: URL) -> MarfaPlace {
        MarfaPlace(server: server.absoluteString, tier: MarfaPlace.defaultTier, tags: MarfaPlace.defaultTags, store: "")
    }

    /// Asked for only so Settings can show the person's name. A sign-in without it keeps memos all the same.
    static let nameScope = "profile.name:read"

    static func authorization(server: URL, keychain: Keychain = .system) throws -> Authorization {
        try Authorization(server: server, client: .init(name: "Little Memos", redirect: redirect, scopes: place(server: server).scopes + [nameScope]),
                          keychain: keychain, service: service)
    }

    /// The kept sign-in, only when it approved every scope Memos asks for. One that approved fewer counts as no
    /// sign-in, so the person is asked to sign in again. A keychain that can't be read throws `KeychainUnreadable`,
    /// which is not the same as no sign-in.
    static func credential(server: URL, keychain: Keychain = .system) throws -> Credential? {
        let kept: Credential?
        do { kept = try authorization(server: server, keychain: keychain).credential() }
        catch { throw KeychainUnreadable(underlying: error) }
        guard let kept, isGranted(kept) else { return nil }
        return kept
    }

    /// Whether a sign-in approved every scope Memos asks for to keep memos.
    static func isGranted(_ credential: Credential) -> Bool {
        MarfaPlace(server: "", tier: MarfaPlace.defaultTier, tags: MarfaPlace.defaultTags, store: "").isGranted(by: credential.scopes)
    }

    struct KeychainUnreadable: LocalizedError {
        let underlying: any Error
        var errorDescription: String? {
            "Memos couldn't read your Marfa sign-in from the keychain: \(underlying.localizedDescription) Unlock the keychain, then try again."
        }
    }

    /// `MARFA_API_URL` and `MARFA_API_KEY` stand in for a sign-in and keep the keychain out of the run.
    /// The test host reads no sign-in at all.
    static let connect = connector(keychain: AppDelegate.isTestHost ? nil : .system)

    /// Reads the sign-in from `keychain`, or reads none when it is nil.
    static func connector(keychain: Keychain?, environment: [String: String] = ProcessInfo.processInfo.environment) -> LibraryStore.Connector {
        { place in
            if let server = try Server.fromEnvironment(environment) { return server }
            guard let keychain, let url = URL(string: place.server),
                  let credential = try credential(server: url, keychain: keychain) else { return nil }
            return try? Server(url: url, credential: credential)
        }
    }

    /// Whether a sign-in can be used without asking the person, from the environment or the keychain.
    static func isSignedIn(server: URL) throws -> Bool {
        if (try? Server.fromEnvironment()) != nil { return true }
        return try credential(server: server) != nil
    }

    /// The name the person gave themselves, where the sign-in lets Memos read it; nil otherwise or when Marfa
    /// can't be reached.
    static func ownerName(server: URL) async -> String? {
        let signedIn: Server
        do {
            if let fromEnvironment = try Server.fromEnvironment() { signedIn = fromEnvironment }
            else if let credential = try credential(server: server) { signedIn = try Server(url: server, credential: credential) }
            else { return nil }
        } catch { return nil }
        guard let name = try? await MarfaAPI.Client(signedIn, timeout: .seconds(10)).getProfile().ok.body.json.name, !name.isEmpty else { return nil }
        return name
    }

    /// Whether an address answers as a Marfa that is set up, for the tick beside it while it is typed.
    static func answers(at server: URL) async -> Bool {
        #if DEBUG
        if StoragePreview.current != nil { return true }
        #endif
        guard let health = try? await Server(url: server, key: "").health(timeout: .seconds(5)) else { return false }
        return health.claimed != false && health.status != .down
    }

    /// The address as a person types it: a scheme is added when they leave it out. Nil when it isn't a server
    /// address.
    static func address(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        let explicit = lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
        guard let url = URL(string: explicit ? trimmed : "https://" + trimmed), let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil, host.contains(".") || host == "localhost" || host.contains(":") else { return nil }
        return url
    }

    /// The address as shown beside a name: the host, with a port only when it isn't the scheme's own.
    static func displayAddress(_ server: String) -> String {
        guard let url = URL(string: server), let host = url.host() else { return server }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    @MainActor
    static func signIn(server: URL) async throws -> Credential {
        let anchor = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor()
        return try await authorization(server: server).signIn(presentingFrom: anchor)
    }

    static func startDeviceSignIn(server: URL) async throws -> DeviceSignIn {
        try await authorization(server: server).startDeviceSignIn()
    }

    /// What the sign-out did at Marfa, or nil when a key from the environment stands in for a sign-in and there was
    /// nothing to end.
    static func signOut(server: URL) async throws -> SignOutOutcome? {
        guard (try? Server.fromEnvironment()) == nil else { return nil }
        return try await authorization(server: server).signOut()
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
