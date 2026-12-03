import Foundation
import AppKit
import Network
import CryptoKit

private struct SpotifyTokenStore: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
}

/// Official Spotify Web API + PKCE client for detecting and controlling Spotify Connect
/// across iPhone, Android, speakers, and other devices.
@MainActor
final class SpotifyConnectService: ObservableObject {
    static let redirectURI = "http://127.0.0.1:43821/callback"
    private static let callbackPort: UInt16 = 43821
    private static let scopes = "user-read-playback-state user-modify-playback-state user-read-currently-playing"

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "spotifyConnectEnabled")
            if isEnabled && isConnected {
                startPolling()
            } else {
                stopPolling()
                if !isEnabled {
                    activeDeviceName = nil
                    activeDeviceType = nil
                    onRemoteUpdate?(nil, false, 0, Date())
                }
            }
        }
    }

    @Published var clientId: String {
        didSet {
            UserDefaults.standard.set(clientId.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "spotifyClientId")
        }
    }

    @Published private(set) var isConnected: Bool = false
    @Published private(set) var isAuthenticating: Bool = false
    @Published private(set) var activeDeviceName: String? = nil
    @Published private(set) var activeDeviceType: String? = nil
    @Published var lastError: String? = nil

    var onRemoteUpdate: ((TrackInfo?, Bool, TimeInterval, Date) -> Void)?

    private var tokenStore: SpotifyTokenStore?
    private var pollTimer: Timer?
    private var isPollingRequestInFlight = false
    private var callbackListener: NWListener?
    private var activeVerifier: String?
    private var activeState: String?

    private static var tokenFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Playback", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("spotify_auth.json")
    }

    init() {
        self.isEnabled = UserDefaults.standard.object(forKey: "spotifyConnectEnabled") as? Bool ?? true
        self.clientId = UserDefaults.standard.string(forKey: "spotifyClientId") ?? ""
        loadTokens()
        if isEnabled && isConnected {
            startPolling()
        }
    }

    // MARK: - OAuth 2.0 PKCE Flow

    func connect() {
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else {
            lastError = "Enter your Spotify Client ID first."
            return
        }
        cancelAuthentication()
        lastError = nil
        isAuthenticating = true

        let verifier = Self.randomURLSafeString(byteCount: 64)
        let challengeData = Data(SHA256.hash(data: Data(verifier.utf8)))
        let challenge = Self.base64URLEncode(challengeData)
        let state = Self.randomURLSafeString(byteCount: 24)
        activeVerifier = verifier
        activeState = state

        do {
            try startCallbackServer()
        } catch {
            isAuthenticating = false
            lastError = "Could not start local OAuth listener on port \(Self.callbackPort): \(error.localizedDescription)"
            return
        }

        var comps = URLComponents(string: "https://accounts.spotify.com/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: cid),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "scope", value: Self.scopes)
        ]

        if let authURL = comps.url {
            NSWorkspace.shared.open(authURL)
        }
    }

    func disconnect() {
        cancelAuthentication()
        stopPolling()
        tokenStore = nil
        try? FileManager.default.removeItem(at: Self.tokenFileURL)
        isConnected = false
        activeDeviceName = nil
        activeDeviceType = nil
        lastError = nil
        onRemoteUpdate?(nil, false, 0, Date())
    }

    func cancelAuthentication() {
        callbackListener?.cancel()
        callbackListener = nil
        activeVerifier = nil
        activeState = nil
        isAuthenticating = false
    }

    private func startCallbackServer() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.callbackPort)!)
        let listener = try NWListener(using: params)
        callbackListener = listener

        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let err) = state {
                Task { @MainActor [weak self] in
                    self?.lastError = "OAuth listener failed: \(err.localizedDescription)"
                    self?.cancelAuthentication()
                }
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                guard let data, let reqStr = String(data: data, encoding: .utf8) else {
                    conn.cancel()
                    return
                }
                let firstLine = reqStr.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                let parts = firstLine.split(separator: " ")
                let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
                let comps = URLComponents(string: "http://127.0.0.1\(rawPath)")
                let code = comps?.queryItems?.first(where: { $0.name == "code" })?.value
                let state = comps?.queryItems?.first(where: { $0.name == "state" })?.value
                let oauthError = comps?.queryItems?.first(where: { $0.name == "error" })?.value

                let ok = (code != nil && oauthError == nil)
                let html = ok
                    ? """
                      <!doctype html><html><body style="font-family:-apple-system,sans-serif;background:#111;color:#fff;display:flex;align-items:center;justify-content:center;height:100vh;margin:0"><div style="text-align:center"><h2>Connected to Playback.mac</h2><p style="opacity:.7">You can close this tab and return to Playback.mac.</p></div></body></html>
                      """
                    : """
                      <!doctype html><html><body style="font-family:-apple-system,sans-serif;background:#111;color:#fff;display:flex;align-items:center;justify-content:center;height:100vh;margin:0"><div style="text-align:center"><h2>Spotify Connection Cancelled</h2><p style="opacity:.7">\(oauthError ?? "No authorization code received.")</p></div></body></html>
                      """
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })

                Task { @MainActor [weak self] in
                    await self?.handleCallback(code: code, state: state, oauthError: oauthError)
                }
            }
        }

        listener.start(queue: .global(qos: .userInitiated))
    }

    private func handleCallback(code: String?, state: String?, oauthError: String?) async {
        defer { cancelAuthentication() }
        if let oauthError {
            lastError = "Spotify declined access: \(oauthError)"
            return
        }
        guard let code, let expected = activeState, state == expected, let verifier = activeVerifier else {
            lastError = "Invalid Spotify OAuth state."
            return
        }
        await exchangeCode(code, verifier: verifier)
    }

    private func exchangeCode(_ code: String, verifier: String) async {
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", Self.redirectURI),
            ("client_id", cid),
            ("code_verifier", verifier)
        ])

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error_description"] as? String
                lastError = msg ?? "Spotify token exchange failed."
                return
            }
            try saveTokenResponse(data)
            lastError = nil
            if isEnabled { startPolling() }
            await pollPlaybackOnce()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func refreshAccessTokenIfNeeded(force: Bool = false) async -> String? {
        guard let store = tokenStore else { return nil }
        if !force && store.expiresAt.timeIntervalSinceNow > 60 {
            return store.accessToken
        }
        guard let refresh = store.refreshToken, !refresh.isEmpty else {
            disconnect()
            return nil
        }
        let cid = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else { return nil }

        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody([
            ("grant_type", "refresh_token"),
            ("refresh_token", refresh),
            ("client_id", cid)
        ])

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            return store.expiresAt > Date() ? store.accessToken : nil
        }
        try? saveTokenResponse(data, fallbackRefreshToken: refresh)
        return tokenStore?.accessToken
    }

    private func saveTokenResponse(_ data: Data, fallbackRefreshToken: String? = nil) throws {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            throw NSError(domain: "SpotifyConnect", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing access token"])
        }
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        let refresh = (json["refresh_token"] as? String) ?? fallbackRefreshToken ?? tokenStore?.refreshToken
        let store = SpotifyTokenStore(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(expiresIn)
        )
        tokenStore = store
        isConnected = true
        if let encoded = try? JSONEncoder().encode(store) {
            try? encoded.write(to: Self.tokenFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.tokenFileURL.path)
        }
    }

    private func loadTokens() {
        guard let data = try? Data(contentsOf: Self.tokenFileURL),
              let store = try? JSONDecoder().decode(SpotifyTokenStore.self, from: data),
              !store.accessToken.isEmpty else {
            isConnected = false
            return
        }
        tokenStore = store
        isConnected = true
    }

    // MARK: - Polling & Playback Detection

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.pollPlaybackOnce()
            }
        }
        Task { @MainActor [weak self] in
            await self?.pollPlaybackOnce()
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func pollPlaybackOnce() async {
        guard isEnabled, isConnected, !isPollingRequestInFlight else { return }
        isPollingRequestInFlight = true
        defer { isPollingRequestInFlight = false }

        guard let token = await refreshAccessTokenIfNeeded() else { return }

        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 5

        let t0 = Date()
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return }
        let t1 = Date()
        let sampled = t0.addingTimeInterval(t1.timeIntervalSince(t0) / 2)

        if http.statusCode == 401 {
            if let fresh = await refreshAccessTokenIfNeeded(force: true) {
                var retry = req
                retry.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
                guard let (rData, rResp) = try? await URLSession.shared.data(for: retry),
                      (rResp as? HTTPURLResponse)?.statusCode == 200 else { return }
                parsePlayerJSON(rData, sampledAt: Date())
            }
            return
        }

        if http.statusCode == 204 {
            activeDeviceName = nil
            activeDeviceType = nil
            onRemoteUpdate?(nil, false, 0, sampled)
            return
        }

        guard http.statusCode == 200 else { return }
        parsePlayerJSON(data, sampledAt: sampled)
    }

    private func parsePlayerJSON(_ data: Data, sampledAt: Date) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let isPlaying = json["is_playing"] as? Bool ?? false
        let progressMs = (json["progress_ms"] as? NSNumber)?.doubleValue ?? 0
        let device = json["device"] as? [String: Any]
        let deviceName = device?["name"] as? String ?? "Spotify Connect"
        let deviceType = device?["type"] as? String ?? "Smartphone"

        activeDeviceName = deviceName
        activeDeviceType = deviceType

        guard let item = json["item"] as? [String: Any],
              let title = item["name"] as? String, !title.isEmpty else {
            onRemoteUpdate?(nil, false, 0, sampledAt)
            return
        }

        let artistsArr = (item["artists"] as? [[String: Any]]) ?? []
        let artist = artistsArr.compactMap { $0["name"] as? String }.joined(separator: ", ")
        let albumObj = item["album"] as? [String: Any]
        let album = albumObj?["name"] as? String ?? ""
        let durationMs = (item["duration_ms"] as? NSNumber)?.doubleValue ?? 0
        let images = (albumObj?["images"] as? [[String: Any]]) ?? []
        let artURL = (images.first?["url"] as? String).flatMap(URL.init(string:))

        let track = TrackInfo(
            title: title,
            artist: artist,
            album: album,
            duration: durationMs / 1000.0,
            source: .spotifyConnect(deviceName: deviceName, deviceType: deviceType),
            artworkURL: artURL,
            artworkData: nil
        )
        onRemoteUpdate?(track, isPlaying, progressMs / 1000.0, sampledAt)
    }

    // MARK: - Remote Control Commands

    func togglePlayPause(isCurrentlyPlaying: Bool) {
        let method = "PUT"
        let path = isCurrentlyPlaying ? "me/player/pause" : "me/player/play"
        Task { await sendCommand(method: method, path: path) }
    }

    func nextTrack() {
        Task {
            await sendCommand(method: "POST", path: "me/player/next")
            try? await Task.sleep(nanoseconds: 350_000_000)
            await pollPlaybackOnce()
        }
    }

    func previousTrack() {
        Task {
            await sendCommand(method: "POST", path: "me/player/previous")
            try? await Task.sleep(nanoseconds: 350_000_000)
            await pollPlaybackOnce()
        }
    }

    func seek(to position: TimeInterval) {
        let ms = max(0, Int(position * 1000))
        Task {
            await sendCommand(method: "PUT", path: "me/player/seek?position_ms=\(ms)")
        }
    }

    private func sendCommand(method: String, path: String) async {
        guard isConnected, let token = await refreshAccessTokenIfNeeded(),
              let url = URL(string: "https://api.spotify.com/v1/\(path)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 5
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            if http.statusCode == 403 {
                lastError = "Spotify Premium is required for remote playback control."
            }
        }
    }

    // MARK: - Helpers

    private func formBody(_ pairs: [(String, String)]) -> Data? {
        var c = URLComponents()
        c.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.percentEncodedQuery?.data(using: .utf8)
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
