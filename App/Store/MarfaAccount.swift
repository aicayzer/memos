import AppKit
import AuthenticationServices
import Foundation
import Marfa
import MarfaAPI

// A development build has its own keychain service, so it never reads the installed app's sign-in.
enum MarfaAccount {
    private static var identifier: String { Bundle.main.bundleIdentifier ?? "com.withmarfa.memos" }

    static var redirect: URL { URL(string: "\(identifier):/signed-in")! }

    static func isSignInRedirect(_ url: URL) -> Bool { url.scheme == identifier && url.path() == redirect.path() }

    static var service: String { "\(identifier).marfa-sign-in" }

    private static func place(server: URL) -> MarfaPlace {
        MarfaPlace(server: server.absoluteString, tier: MarfaPlace.defaultTier, tags: MarfaPlace.defaultTags, store: "")
    }

    static let nameScope = "profile.name:read"

    static func authorization(server: URL, keychain: Keychain = .system) throws -> Authorization {
        try Authorization(server: server, client: .init(name: "Little Memos", redirect: redirect, scopes: place(server: server).scopes + [nameScope]),
                          keychain: keychain, service: service)
    }

    static func credential(server: URL, keychain: Keychain = .system) throws -> Credential? {
        let kept: Credential?
        do { kept = try authorization(server: server, keychain: keychain).credential() }
        catch { throw KeychainUnreadable(underlying: error) }
        guard let kept, isGranted(kept) else { return nil }
        return kept
    }

    static func isGranted(_ credential: Credential) -> Bool {
        MarfaPlace(server: "", tier: MarfaPlace.defaultTier, tags: MarfaPlace.defaultTags, store: "").isGranted(by: credential.scopes)
    }

    struct KeychainUnreadable: LocalizedError {
        let underlying: any Error
        var errorDescription: String? {
            "Memos couldn't read your Marfa sign-in from the keychain: \(underlying.localizedDescription) Unlock the keychain, then try again."
        }
    }

    static let connect = connector(keychain: AppDelegate.isTestHost ? nil : .system)

    static func connector(keychain: Keychain?, environment: [String: String] = ProcessInfo.processInfo.environment) -> LibraryStore.Connector {
        { place in
            if let server = try Server.fromEnvironment(environment) { return server }
            guard let keychain, let url = URL(string: place.server),
                  let credential = try credential(server: url, keychain: keychain) else { return nil }
            return try? Server(url: url, credential: credential)
        }
    }

    static func isSignedIn(server: URL) throws -> Bool {
        if (try? Server.fromEnvironment()) != nil { return true }
        return try credential(server: server) != nil
    }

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

    static func answers(at server: URL) async -> Bool {
        #if DEBUG
        if StoragePreview.current != nil { return true }
        #endif
        guard let health = try? await Server(url: server, key: "").health(timeout: .seconds(5)) else { return false }
        return health.claimed != false && health.status != .down
    }

    static func address(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        let explicit = lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
        guard let url = URL(string: explicit ? trimmed : "https://" + trimmed), let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil, host.contains(".") || host == "localhost" || host.contains(":") else { return nil }
        return url
    }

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

    static func signOut(server: URL) async throws -> SignOutOutcome? {
        guard (try? Server.fromEnvironment()) == nil else { return nil }
        return try await authorization(server: server).signOut()
    }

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
    static let shared: LibraryStore = {
        if AppDelegate.isTestHost {
            return LibraryStore(fileURL: AppDelegate.testHostFolder.appending(path: "store.json"))
        }
        do { return try LibraryStore.inApplicationSupport(connect: MarfaAccount.connect) }
        catch { fatalError("memo store unavailable: \(error)") }
    }()
}
