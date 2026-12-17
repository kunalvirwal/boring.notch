//
//  SpotifyLibrary.swift
//  boringNotch
//
//  Likes and unlikes the playing Spotify track through the Spotify Web API.
//
//  Security:
//  - Sign-in is OAuth 2 Authorization Code with PKCE: no client secret exists,
//    and an intercepted code is useless without the verifier held in memory.
//  - The sign-in page runs in ASWebAuthenticationSession, which hands the
//    redirect straight back to this process; the scheme is not registered with
//    Launch Services, so no other app can receive it.
//  - Only two scopes are asked for: user-library-read and user-library-modify.
//  - The refresh token lives in the app's own preferences, inside its sandbox
//    container; other apps can't read it without macOS asking. The access
//    token stays in memory. Neither is ever logged.
//  - Requests go only to accounts.spotify.com and api.spotify.com over HTTPS,
//    through an ephemeral URLSession (no cookies or cache on disk).
//

import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

@MainActor
final class SpotifyLibrary: NSObject, ObservableObject {
    static let shared = SpotifyLibrary()

    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    static let redirectScheme = "boringnotch-spotify"
    static let redirectURI = "\(redirectScheme)://callback"
    static let scopes = "user-library-read user-library-modify"

    @Published private(set) var status: Status = .disconnected
    @Published private(set) var clientID: String

    var isConnected: Bool { status == .connected }

    private static let clientIDKey = "spotifyClientID"
    private let refreshTokenStore = StoredSecret(key: "spotifyRefreshToken")

    private var accessToken: String?
    private var accessTokenExpiry: Date = .distantPast
    private var refreshTask: Task<String?, Never>?
    private var authSession: ASWebAuthenticationSession?

    /// Liked state per track URI, with when it was fetched.
    private var likedCache: [String: (liked: Bool, fetched: Date)] = [:]
    private var inFlightChecks: [String: Task<Bool?, Never>] = [:]

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    private override init() {
        clientID = UserDefaults.standard.string(forKey: Self.clientIDKey) ?? ""
        super.init()
        if Self.isValidClientID(clientID), refreshTokenStore.read() != nil {
            status = .connected
        }
    }

    // MARK: - Settings

    static func isValidClientID(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy(\.isHexDigit)
    }

    /// Changing the client ID signs out: tokens belong to one client.
    func setClientID(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != clientID else { return }
        disconnect()
        clientID = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.clientIDKey)
    }

    // MARK: - Connecting

    func connect() {
        guard Self.isValidClientID(clientID) else {
            status = .failed(String(localized: "Enter your app's Client ID first."))
            return
        }
        guard status != .connecting else { return }
        authSession?.cancel()

        let verifier = Self.randomURLSafeString(byteCount: 64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafeString(byteCount: 32)

        var components = URLComponents(string: "https://accounts.spotify.com/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "scope", value: Self.scopes),
        ]
        guard let url = components.url else { return }

        status = .connecting
        let authSession = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.redirectScheme) { [weak self] callbackURL, error in
            Task { @MainActor in
                await self?.finishSignIn(callbackURL: callbackURL, error: error, verifier: verifier, state: state)
            }
        }
        authSession.presentationContextProvider = self
        authSession.prefersEphemeralWebBrowserSession = true
        self.authSession = authSession
        if !authSession.start() {
            self.authSession = nil
            status = .failed(String(localized: "Couldn't open the Spotify sign-in window."))
        }
    }

    func disconnect() {
        authSession?.cancel()
        authSession = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTokenStore.delete()
        accessToken = nil
        accessTokenExpiry = .distantPast
        likedCache.removeAll()
        inFlightChecks.values.forEach { $0.cancel() }
        inFlightChecks.removeAll()
        status = .disconnected
    }

    private func finishSignIn(callbackURL: URL?, error: Error?, verifier: String, state: String) async {
        authSession = nil
        if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
            status = .disconnected
            return
        }
        guard error == nil,
              let callbackURL,
              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              components.scheme == Self.redirectScheme,
              components.host == "callback"
        else {
            status = .failed(String(localized: "Spotify sign-in didn't finish."))
            return
        }
        let items = components.queryItems ?? []
        // The state must match the one we sent, or the reply is not ours.
        guard let returnedState = items.first(where: { $0.name == "state" })?.value,
              Self.constantTimeEquals(returnedState, state)
        else {
            status = .failed(String(localized: "Spotify sign-in was rejected: state mismatch."))
            return
        }
        if items.contains(where: { $0.name == "error" }) {
            status = .disconnected
            return
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            status = .failed(String(localized: "Spotify sign-in didn't return a code."))
            return
        }

        let result = await requestToken([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
        ])
        switch result {
        case .success(let token):
            guard let refresh = token.refreshToken, refreshTokenStore.write(refresh) else {
                status = .failed(String(localized: "Couldn't save the Spotify sign-in."))
                return
            }
            if let granted = token.scope, !Self.scopes.split(separator: " ").allSatisfy({ granted.split(separator: " ").contains($0) }) {
                refreshTokenStore.delete()
                status = .failed(String(localized: "Spotify didn't grant access to your library."))
                return
            }
            accessToken = token.accessToken
            accessTokenExpiry = Date().addingTimeInterval(TimeInterval(token.expiresIn) - 60)
            likedCache.removeAll()
            status = .connected
        case .failure(let failure):
            status = .failed(failure.message)
        }
    }

    // MARK: - Library

    /// The last known liked state, if fetched for this track.
    func cachedLiked(_ uri: String) -> Bool? {
        likedCache[uri]?.liked
    }

    /// Whether the track is in Liked Songs. Served from cache when fresh.
    func isLiked(_ uri: String, maxAge: TimeInterval = 30) async -> Bool? {
        guard isConnected, Self.isTrackURI(uri) else { return nil }
        if let cached = likedCache[uri], Date().timeIntervalSince(cached.fetched) < maxAge {
            return cached.liked
        }
        if let running = inFlightChecks[uri] { return await running.value }

        let task = Task<Bool?, Never> { [weak self] in
            guard let self else { return nil }
            let response = await self.apiRequest(method: "GET", path: "/v1/me/library/contains", uri: uri)
            guard let data = response,
                  let values = try? JSONDecoder().decode([Bool].self, from: data),
                  let liked = values.first
            else { return nil }
            return liked
        }
        inFlightChecks[uri] = task
        let liked = await task.value
        inFlightChecks[uri] = nil
        if let liked { likedCache[uri] = (liked, Date()) }
        return liked
    }

    /// Saves or removes the track. Returns the new state, or nil on failure.
    func setLiked(_ liked: Bool, uri: String) async -> Bool? {
        guard isConnected, Self.isTrackURI(uri) else { return nil }
        let response = await apiRequest(method: liked ? "PUT" : "DELETE", path: "/v1/me/library", uri: uri)
        guard response != nil else { return nil }
        likedCache[uri] = (liked, Date())
        return liked
    }

    /// `spotify:track:` plus a 22-character base-62 id. Local files, ads and
    /// podcasts are refused.
    static func isTrackURI(_ value: String) -> Bool {
        let prefix = "spotify:track:"
        guard value.hasPrefix(prefix) else { return false }
        let id = value.dropFirst(prefix.count)
        return id.count == 22 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// The playing track's URI, read from the Spotify app.
    static func currentTrackURI() async -> String? {
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == MediaAppBundleID.spotify }) else {
            return nil
        }
        let script = """
        tell application "Spotify"
            try
                return id of current track
            on error
                return ""
            end try
        end tell
        """
        guard let value = try? await AppleScriptHelper.execute(script)?.stringValue, isTrackURI(value) else { return nil }
        return value
    }

    // MARK: - HTTP

    private func apiRequest(method: String, path: String, uri: String, retried: Bool = false) async -> Data? {
        guard let token = await validAccessToken() else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.spotify.com"
        components.path = path
        components.queryItems = [URLQueryItem(name: "uris", value: uri)]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else { return nil }

        switch http.statusCode {
        case 200..<300:
            return data
        case 401 where !retried:
            accessToken = nil
            accessTokenExpiry = .distantPast
            return await apiRequest(method: method, path: path, uri: uri, retried: true)
        case 403:
            Log.music.error("[SpotifyLibrary] Spotify refused the request (403)")
            status = .failed(String(localized: "Spotify refused access. Your account must be the app's owner or on its User Management list, and the owner needs Premium."))
            return nil
        default:
            Log.music.error("[SpotifyLibrary] Spotify request failed: HTTP \(http.statusCode)")
            return nil
        }
    }

    private func validAccessToken() async -> String? {
        if let accessToken, Date() < accessTokenExpiry { return accessToken }
        if let refreshTask { return await refreshTask.value }
        let task = Task<String?, Never> { [weak self] in
            await self?.refreshAccessToken()
        }
        refreshTask = task
        let token = await task.value
        refreshTask = nil
        return token
    }

    private func refreshAccessToken() async -> String? {
        guard let refresh = refreshTokenStore.read(), Self.isValidClientID(clientID) else {
            if status == .connected { status = .disconnected }
            return nil
        }
        switch await requestToken([
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": clientID,
        ]) {
        case .success(let token):
            // Spotify may rotate the refresh token; the old one then stops working.
            if let rotated = token.refreshToken, rotated != refresh {
                _ = refreshTokenStore.write(rotated)
            }
            accessToken = token.accessToken
            accessTokenExpiry = Date().addingTimeInterval(TimeInterval(token.expiresIn) - 60)
            return token.accessToken
        case .failure(let failure):
            if failure.revoked {
                disconnect()
                status = .failed(String(localized: "Spotify sign-in expired or was revoked. Connect again."))
            }
            return nil
        }
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let expiresIn: Int
        let refreshToken: String?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
            case scope
        }
    }

    private struct TokenFailure: Error {
        let message: String
        /// invalid_grant: the refresh token expired, was revoked or replaced.
        var revoked = false
    }

    private func requestToken(_ form: [String: String]) async -> Result<TokenResponse, TokenFailure> {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(form)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else {
            return .failure(TokenFailure(message: String(localized: "Couldn't reach Spotify.")))
        }
        if (200..<300).contains(http.statusCode),
           let token = try? JSONDecoder().decode(TokenResponse.self, from: data),
           !token.accessToken.isEmpty {
            return .success(token)
        }
        let errorCode = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        Log.music.error("[SpotifyLibrary] Token request failed: HTTP \(http.statusCode) \(errorCode ?? "", privacy: .public)")
        if errorCode == "invalid_grant" {
            return .failure(TokenFailure(message: String(localized: "Spotify sign-in expired. Connect again."), revoked: true))
        }
        if errorCode == "invalid_client" {
            return .failure(TokenFailure(message: String(localized: "Spotify didn't recognise this Client ID."), revoked: true))
        }
        return .failure(TokenFailure(message: String(localized: "Spotify sign-in failed (HTTP \(http.statusCode)).")))
    }

    // MARK: - Helpers

    private static func formEncode(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(form.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

extension SpotifyLibrary: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) ?? NSWindow()
        }
    }
}

/// One string in the app's own preferences (inside its sandbox container).
/// The app reads it without any prompt; other apps can't read the container
/// without macOS asking the user first.
struct StoredSecret: Sendable {
    let key: String

    func read() -> String? {
        guard let value = UserDefaults.standard.string(forKey: key), !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    func write(_ value: String) -> Bool {
        UserDefaults.standard.set(value, forKey: key)
        return true
    }

    func delete() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
