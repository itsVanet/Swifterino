import Observation
import SwiftUI

/// Handles the Twitch OAuth Implicit Grant flow and stores the resulting
/// access token securely in the Keychain.
///
/// Twitch's registered redirect_uri here is `http://localhost:3000` (see
/// AppConfig). Since ASWebAuthenticationSession can only intercept custom,
/// non-http(s) schemes before they hit the network, we can't use it for a
/// plain http/https redirect without a real server listening on that port.
/// Instead, sign-in is shown in an embedded WKWebView (TwitchAuthWebView)
/// whose navigation delegate watches every URL the web view is about to
/// load; the moment it matches our redirect_uri, we cancel the navigation
/// ourselves and read the token straight out of the URL, so nothing ever
/// actually tries to connect to localhost:3000.
@Observable
final class TwitchAuthManager: NSObject {
    var isAuthenticated: Bool = false
    var accessToken: String?
    var loginName: String?
    /// The account's Twitch display name (may differ in case/diacritics from
    /// `loginName`) and avatar, used by the sidebar's profile row.
    var displayName: String?
    var profileImageURL: URL?
    var authError: String?

    /// Non-nil while the sign-in web view should be shown. LoginView
    /// presents a sheet driven by this.
    var pendingAuthURL: URL?

    private let keychainService = "com.yourcompany.TwitchChatClient.token"
    private let grantedScopesDefaultsKey = "swifterino.oauthGrantedScopes"
    private let loginDefaultsKey = "swifterino.oauthLogin"
    private let displayNameDefaultsKey = "swifterino.oauthDisplayName"
    private let profileImageURLDefaultsKey = "swifterino.oauthProfileImageURL"

    @ObservationIgnored private var validationTask: Task<Void, Never>?
    @ObservationIgnored private var rejectionObserver: NSObjectProtocol?

    override init() {
        super.init()
        loadStoredToken()
        // Helix (a 401) and chat (a refused login) report a token Twitch no
        // longer accepts; confirm with Twitch's validate endpoint before
        // signing out, so one odd response can't log anyone out.
        rejectionObserver = NotificationCenter.default.addObserver(
            forName: .twitchTokenRejected, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.validateToken() }
        }
        startValidationLoop()
    }

    func signIn() {
        var components = URLComponents(string: "https://id.twitch.tv/oauth2/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: AppConfig.twitchClientID),
            URLQueryItem(name: "redirect_uri", value: AppConfig.redirectURI),
            URLQueryItem(name: "response_type", value: "token"),
            URLQueryItem(name: "scope", value: AppConfig.oauthScopes.joined(separator: " "))
        ]

        guard let authURL = components.url else {
            authError = "Invalid auth configuration"
            return
        }
        authError = nil
        pendingAuthURL = authURL
    }

    func cancelSignIn() {
        pendingAuthURL = nil
    }

    /// Called by TwitchAuthWebView's navigation delegate for every URL the
    /// embedded browser is about to load. Returns `true` (and the web view
    /// cancels that navigation) once the URL matches our redirect_uri.
    func handleRedirectAttempt(_ url: URL) -> Bool {
        guard url.absoluteString.hasPrefix(AppConfig.redirectURI) else { return false }

        pendingAuthURL = nil
        guard let token = Self.extractAccessToken(from: url) else {
            authError = "Could not read access token from Twitch's response"
            return true
        }
        handleNewToken(token, grantedScopes: Self.extractGrantedScopes(from: url))
        return true
    }

    /// Twitch expects apps to validate the token when they start and then
    /// about once an hour; a revoked or expired token is found this way
    /// instead of by every request failing without a reason.
    private func startValidationLoop() {
        validationTask?.cancel()
        validationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.accessToken != nil else { return }
                await self.validateToken()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Asks Twitch whether the current token is still good. Only a definite
    /// "no" (401) signs out. Being offline, or any other answer, keeps the
    /// session, so a flaky connection never logs anyone out.
    func validateToken() async {
        guard let token = accessToken else { return }
        var request = URLRequest(url: URL(string: "https://id.twitch.tv/oauth2/validate")!)
        request.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let result = try? await URLSession.shared.data(for: request),
              let http = result.1 as? HTTPURLResponse else { return }
        // Ignore the answer if the user signed in again while it was in flight.
        guard http.statusCode == 401, token == accessToken else { return }
        expireSession()
    }

    private func expireSession() {
        validationTask?.cancel()
        signOut()
        authError = "Your Twitch sign-in expired. Please sign in again."
    }

    func signOut() {
        accessToken = nil
        loginName = nil
        displayName = nil
        profileImageURL = nil
        isAuthenticated = false
        KeychainStore.delete(service: keychainService)
        UserDefaults.standard.removeObject(forKey: grantedScopesDefaultsKey)
        UserDefaults.standard.removeObject(forKey: loginDefaultsKey)
        UserDefaults.standard.removeObject(forKey: displayNameDefaultsKey)
        UserDefaults.standard.removeObject(forKey: profileImageURLDefaultsKey)
    }

    private func handleNewToken(_ token: String, grantedScopes: Set<String> = Set(AppConfig.oauthScopes)) {
        accessToken = token
        isAuthenticated = true
        guard KeychainStore.save(token, service: keychainService) else {
            accessToken = nil
            isAuthenticated = false
            authError = "Couldn't save the sign-in securely in Keychain."
            return
        }
        UserDefaults.standard.set(Array(grantedScopes), forKey: grantedScopesDefaultsKey)
        startValidationLoop()

        Task {
            await self.fetchProfile(token: token)
        }
    }

    /// Twitch's Helix "Get Users" endpoint requires the Client-Id header
    /// alongside the bearer token to resolve who just logged in, and also
    /// returns their display name and avatar in the same response.
    private func fetchProfile(token: String) async {
        var request = URLRequest(url: AppConfig.twitchHelixBaseURL.appendingPathComponent("users"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let decoded = try JSONDecoder().decode(HelixUsersResponse.self, from: data)
            if let user = decoded.data.first {
                await MainActor.run {
                    self.loginName = user.login
                    self.displayName = user.display_name ?? user.login
                    self.profileImageURL = user.profile_image_url.flatMap(URL.init(string:))
                    self.saveCachedProfile(login: user.login,
                                            displayName: user.display_name ?? user.login,
                                            profileImageURL: user.profile_image_url)
                }
            }
        } catch {
            await MainActor.run { self.authError = "Signed in, but couldn't fetch your username: \(error.localizedDescription)" }
        }
    }

    private func loadStoredToken() {
        if let token = KeychainStore.load(service: keychainService) {
            let storedScopes = Self.normalizedScopes(
                UserDefaults.standard.stringArray(forKey: grantedScopesDefaultsKey) ?? []
            )
            guard storedScopes.isSuperset(of: Set(AppConfig.oauthScopes)) else {
                KeychainStore.delete(service: keychainService)
                UserDefaults.standard.removeObject(forKey: grantedScopesDefaultsKey)
                authError = "Please sign in again to grant the app's new permissions."
                return
            }
            accessToken = token
            isAuthenticated = true
            // Restore enough non-secret profile data synchronously for the
            // chat UI to open immediately. Network profile refresh happens
            // afterwards, so a slow/offline connection no longer makes an
            // otherwise valid Keychain session look logged out.
            loginName = UserDefaults.standard.string(forKey: loginDefaultsKey)
            displayName = UserDefaults.standard.string(forKey: displayNameDefaultsKey) ?? loginName
            profileImageURL = UserDefaults.standard.string(forKey: profileImageURLDefaultsKey).flatMap(URL.init(string:))
            Task { await fetchProfile(token: token) }
        }
    }

    private func saveCachedProfile(login: String, displayName: String, profileImageURL: String?) {
        UserDefaults.standard.set(login, forKey: loginDefaultsKey)
        UserDefaults.standard.set(displayName, forKey: displayNameDefaultsKey)
        UserDefaults.standard.set(profileImageURL, forKey: profileImageURLDefaultsKey)
    }

    private static func extractAccessToken(from url: URL) -> String? {
        // Twitch returns the token in the URL fragment: http://localhost:3000/#access_token=...&scope=...
        guard let fragment = url.fragment else { return nil }
        let params = fragment
            .split(separator: "&")
            .reduce(into: [String: String]()) { result, pair in
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    result[String(parts[0])] = String(parts[1])
                }
            }
        return params["access_token"]
    }

    private static func extractGrantedScopes(from url: URL) -> Set<String> {
        guard let fragment = url.fragment,
              let encoded = fragment.split(separator: "&").first(where: { $0.hasPrefix("scope=") }) else { return [] }
        return normalizedScopes([String(encoded.dropFirst("scope=".count))])
    }

    /// OAuth form-style query strings commonly encode spaces as plus signs,
    /// not %20. Treat both forms as separators. Without this normalization a
    /// valid list such as chat:read+chat:edit looked like one unknown
    /// permission at the next launch, which triggered token deletion.
    private static func normalizedScopes(_ rawScopes: [String]) -> Set<String> {
        Set(rawScopes.flatMap { raw in
            let decoded = raw
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? raw
            return decoded.split(whereSeparator: \.isWhitespace).map(String.init)
        })
    }
}

private struct HelixUsersResponse: Decodable {
    struct User: Decodable {
        let login: String
        let display_name: String?
        let profile_image_url: String?
    }
    let data: [User]
}

extension Notification.Name {
    /// Posted when Twitch rejects the stored token (Helix 401, or IRC
    /// "Login authentication failed"). `TwitchAuthManager` then validates it.
    static let twitchTokenRejected = Notification.Name("swifterino.twitchTokenRejected")
}
