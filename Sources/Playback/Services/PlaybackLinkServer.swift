import Foundation
import AppKit
import Network
import CryptoKit
import Darwin

/// Local Wi-Fi Bonjour (`_playback-mac._tcp`) HTTP + WebSocket bridge allowing iPhone
/// (Apple Shortcuts / companion apps) and Android (Tasker / MacroDroid / LinkMyDroid bridges)
/// to push active track + timestamp updates and receive play/pause/skip/seek commands.
@MainActor
final class PlaybackLinkServer: ObservableObject {
    static let defaultPort: UInt16 = 48291
    static let bonjourType = "_playback-mac._tcp"

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "playbackLinkEnabled")
            if isEnabled {
                start()
            } else {
                stop()
                onRemoteUpdate?(nil, false, 0, Date())
            }
        }
    }

    @Published var requireToken: Bool {
        didSet { UserDefaults.standard.set(requireToken, forKey: "playbackLinkRequireToken") }
    }

    @Published var pairingToken: String {
        didSet { UserDefaults.standard.set(pairingToken, forKey: "playbackLinkToken") }
    }

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var port: UInt16 = defaultPort
    @Published private(set) var connectedClientsCount: Int = 0
    @Published private(set) var lastConnectedDevice: String? = nil
    @Published private(set) var lastCommandSummary: String = ""
    @Published private(set) var localAddresses: [String] = []
    @Published var lastError: String? = nil

    var onRemoteUpdate: ((TrackInfo?, Bool, TimeInterval, Date) -> Void)?

    private var listener: NWListener?
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private let netQueue = DispatchQueue(label: "playback.link.network")
    private var webSocketClients: [ObjectIdentifier: WebSocketClient] = [:]
    private var keepaliveTimer: Timer?
    private var pendingCommands: [(createdAt: Date, payload: [String: Any])] = []

    init() {
        self.isEnabled = UserDefaults.standard.object(forKey: "playbackLinkEnabled") as? Bool ?? true
        self.requireToken = UserDefaults.standard.object(forKey: "playbackLinkRequireToken") as? Bool ?? true
        if let savedToken = UserDefaults.standard.string(forKey: "playbackLinkToken"), !savedToken.isEmpty {
            self.pairingToken = savedToken
        } else {
            let fresh = Self.generateToken()
            self.pairingToken = fresh
            UserDefaults.standard.set(fresh, forKey: "playbackLinkToken")
        }
        self.localAddresses = Self.resolveLocalIPAddresses()
        if isEnabled {
            start()
        }
    }

    func regenerateToken() {
        pairingToken = Self.generateToken()
    }

    func refreshAddresses() {
        localAddresses = Self.resolveLocalIPAddresses()
    }

    var primaryEndpointURL: String {
        let host = localAddresses.first ?? "127.0.0.1"
        return "http://\(host):\(port)/v1/playback"
    }

    var pairingPageURL: String {
        let host = localAddresses.first ?? "127.0.0.1"
        return "http://\(host):\(port)/pair?token=\(pairingToken)"
    }

    var hasBundledAndroidCompanion: Bool {
        Bundle.main.url(forResource: "PlaybackLink", withExtension: "apk") != nil
    }

    var sampleCurlCommand: String {
        """
        curl -X POST "\(primaryEndpointURL)" \\
          -H "Content-Type: application/json" \\
          -H "X-Playback-Token: \(pairingToken)" \\
          -d '{"title":"Song Name","artist":"Artist","album":"Album","duration":210,"position":12.5,"isPlaying":true,"deviceName":"Phone","appName":"Music"}'
        """
    }

    var sampleJSONBody: String {
        """
        {
          "title": "Song Title",
          "artist": "Artist Name",
          "album": "Album Name",
          "duration": 210,
          "position": 12.5,
          "isPlaying": true,
          "deviceName": "iPhone",
          "appName": "Apple Music"
        }
        """
    }

    // MARK: - Lifecycle

    func start() {
        guard isEnabled, listener == nil else { return }
        localAddresses = Self.resolveLocalIPAddresses()
        lastError = nil
        bindListener(preferredPort: Self.defaultPort)
        startPathMonitor()
        startWakeObserver()
        keepaliveTimer?.invalidate()
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for client in self.webSocketClients.values {
                    client.sendPing()
                }
            }
        }
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAddresses()
            }
        }
        monitor.start(queue: netQueue)
        pathMonitor = monitor
    }

    private func startWakeObserver() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                self.refreshAddresses()
                if self.listener == nil || !self.isRunning {
                    self.listener?.cancel()
                    self.listener = nil
                    self.bindListener(preferredPort: Self.defaultPort)
                }
            }
        }
    }

    private func bindListener(preferredPort: UInt16?) {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwPort: NWEndpoint.Port? = preferredPort.flatMap { NWEndpoint.Port(rawValue: $0) }
            let l = try NWListener(using: params, on: nwPort ?? .any)
            let serviceName = Host.current().localizedName ?? "Playback.mac"
            l.service = NWListener.Service(name: serviceName, type: Self.bonjourType)

            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.port = l.port?.rawValue ?? Self.defaultPort
                        self.lastError = nil
                    case .failed(let err):
                        self.listener?.cancel()
                        self.listener = nil
                        if preferredPort != nil {
                            // Fall back cleanly to any ephemeral port if 48291 is occupied.
                            self.bindListener(preferredPort: nil)
                        } else {
                            self.isRunning = false
                            self.lastError = "Playback Link server error: \(err.localizedDescription)"
                        }
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }

            l.newConnectionHandler = { [weak self] conn in
                self?.accept(connection: conn)
            }

            listener = l
            l.start(queue: netQueue)
        } catch {
            if preferredPort != nil {
                bindListener(preferredPort: nil)
            } else {
                isRunning = false
                lastError = error.localizedDescription
            }
        }
    }

    func stop() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        listener?.cancel()
        listener = nil
        for (_, client) in webSocketClients {
            client.close()
        }
        webSocketClients.removeAll()
        connectedClientsCount = 0
        isRunning = false
    }

    // MARK: - Remote Commands (Mac -> Phone)

    func sendCommand(_ command: String, position: TimeInterval? = nil) {
        var payload: [String: Any] = [
            "id": UUID().uuidString,
            "type": "command",
            "command": command,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let position {
            payload["position"] = position
        }

        lastCommandSummary = "\(command) (ws:\(webSocketClients.count))"

        // 1. Push immediately over active WebSockets
        if !webSocketClients.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            for client in webSocketClients.values {
                client.sendText(text)
            }
        }

        // 2. Queue for HTTP-polling bridges when no live WebSocket is open
        if webSocketClients.isEmpty {
            let cutoff = Date().addingTimeInterval(-30)
            pendingCommands.removeAll { $0.createdAt < cutoff }
            pendingCommands.append((Date(), payload))
            if pendingCommands.count > 10 {
                pendingCommands.removeFirst(pendingCommands.count - 10)
            }
        }
    }

    private func drainPendingCommands() -> [[String: Any]] {
        let cutoff = Date().addingTimeInterval(-30)
        pendingCommands.removeAll { $0.createdAt < cutoff }
        let items = pendingCommands.map(\.payload)
        pendingCommands.removeAll()
        return items
    }

    // MARK: - TCP / HTTP / WebSocket Handling

    private nonisolated func accept(connection: NWConnection) {
        connection.start(queue: netQueue)
        var buffer = Data()

        func receiveLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { connection.cancel(); return }
                if let data, !data.isEmpty {
                    buffer.append(data)
                    if let parsed = Self.tryParseHTTPRequest(from: buffer) {
                        Task { @MainActor [weak self] in
                            self?.handleHTTPRequest(parsed, on: connection)
                        }
                        return
                    }
                }
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    receiveLoop()
                }
            }
        }
        receiveLoop()
    }

    private func handleHTTPRequest(_ req: ParsedHTTPRequest, on connection: NWConnection) {
        let pathOnly = req.target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.target
        let comps = URLComponents(string: "http://127.0.0.1\(req.target)")
        let queryToken = comps?.queryItems?.first(where: { $0.name == "token" })?.value
        let headerToken = req.headers["x-playback-token"]
        let providedToken = headerToken ?? queryToken

        if pathOnly == "/v1/ping" && req.method == "GET" {
            let tokenValid = !requireToken || (providedToken == pairingToken)
            sendJSON([
                "app": "Playback.mac",
                "version": "1.1.0",
                "port": port,
                "requiresToken": requireToken,
                "paired": tokenValid,
                "connectedDevice": lastConnectedDevice ?? NSNull(),
                "wsClients": webSocketClients.count,
                "lastCommand": lastCommandSummary.isEmpty ? NSNull() : lastCommandSummary
            ], status: "200 OK", on: connection)
            return
        }

        if requireToken && providedToken != pairingToken {
            if pathOnly == "/" || pathOnly == "/pair" {
                sendHTML(unauthorizedPairHTML, status: "401 Unauthorized", on: connection)
            } else {
                sendJSON(["ok": false, "error": "Invalid or missing X-Playback-Token"], status: "401 Unauthorized", on: connection)
            }
            return
        }

        // WebSocket upgrade for low-latency bidirectional sync
        if req.headers["upgrade"]?.lowercased() == "websocket",
           pathOnly == "/v1/ws",
           let wsKey = req.headers["sec-websocket-key"] {
            upgradeToWebSocket(key: wsKey, leftover: req.leftoverData, on: connection)
            return
        }

        switch (req.method, pathOnly) {
        case ("GET", "/"), ("GET", "/pair"):
            let reqHost = req.headers["host"] ?? "\(localAddresses.first ?? "127.0.0.1"):\(port)"
            sendHTML(mobilePairingHTML(hostHeader: reqHost), status: "200 OK", on: connection)

        case ("GET", "/download/android"):
            if let apkURL = Bundle.main.url(forResource: "PlaybackLink", withExtension: "apk"),
               let data = try? Data(contentsOf: apkURL) {
                sendBinary(
                    data,
                    contentType: "application/vnd.android.package-archive",
                    filename: "PlaybackLink.apk",
                    on: connection
                )
            } else {
                sendJSON(["ok": false, "error": "Android companion APK is not bundled in this build"], status: "404 Not Found", on: connection)
            }

        case ("POST", "/v1/playback"):
            if processIncomingJSONPayload(req.body) {
                let cmds = drainPendingCommands()
                sendJSON(["ok": true, "pendingCommands": cmds], status: "200 OK", on: connection)
            } else {
                sendJSON(["ok": false, "error": "Expected JSON with non-empty 'title'"], status: "400 Bad Request", on: connection)
            }

        case ("GET", "/v1/commands"):
            let cmds = drainPendingCommands()
            sendJSON(["ok": true, "commands": cmds], status: "200 OK", on: connection)

        case ("POST", "/v1/disconnect"):
            lastConnectedDevice = nil
            onRemoteUpdate?(nil, false, 0, Date())
            sendJSON(["ok": true], status: "200 OK", on: connection)

        default:
            sendJSON(["ok": false, "error": "Not found"], status: "404 Not Found", on: connection)
        }
    }

    @discardableResult
    private func processIncomingJSONPayload(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let msgType = json["type"] as? String ?? ""
        if msgType == "hello" {
            let dev = (json["deviceName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !dev.isEmpty {
                lastConnectedDevice = dev
            }
            return true
        }
        if msgType == "disconnect" {
            lastConnectedDevice = nil
            onRemoteUpdate?(nil, false, 0, Date())
            return true
        }

        let title = (json["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return false }

        let artist = (json["artist"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let album = (json["album"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = (json["duration"] as? NSNumber)?.doubleValue ?? 0
        let position = (json["position"] as? NSNumber)?.doubleValue ?? 0
        let isPlaying = json["isPlaying"] as? Bool ?? true
        let deviceName = (json["deviceName"] as? String ?? "Remote Device").trimmingCharacters(in: .whitespacesAndNewlines)
        let appName = (json["appName"] as? String ?? "Music").trimmingCharacters(in: .whitespacesAndNewlines)
        let artURL = (json["artworkURL"] as? String).flatMap(URL.init(string:))
        let artData = (json["artworkBase64"] as? String).flatMap { Data(base64Encoded: $0) }

        lastConnectedDevice = deviceName.isEmpty ? appName : deviceName
        let track = TrackInfo(
            title: title,
            artist: artist,
            album: album,
            duration: max(0, duration),
            source: .playbackLink(deviceName: deviceName, appName: appName),
            artworkURL: artURL,
            artworkData: artData
        )
        onRemoteUpdate?(track, isPlaying, max(0, position), Date())
        return true
    }

    private func upgradeToWebSocket(key: String, leftover: Data, on connection: NWConnection) {
        let magic = key.trimmingCharacters(in: .whitespacesAndNewlines) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let sha1 = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(sha1).base64EncodedString()

        let headers = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        let client = WebSocketClient(
            connection: connection,
            queue: netQueue,
            initialBuffer: leftover,
            onText: { [weak self] text in
                guard let data = text.data(using: .utf8) else { return }
                Task { @MainActor [weak self] in
                    self?.processIncomingJSONPayload(data)
                }
            },
            onClose: { [weak self] id in
                Task { @MainActor [weak self] in
                    self?.webSocketClients.removeValue(forKey: id)
                    self?.connectedClientsCount = self?.webSocketClients.count ?? 0
                }
            }
        )

        webSocketClients[client.identifier] = client
        connectedClientsCount = webSocketClients.count

        connection.send(content: Data(headers.utf8), completion: .contentProcessed { err in
            if err == nil {
                client.startReading()
            } else {
                client.close()
            }
        })
    }

    private func sendJSON(_ object: [String: Any], status: String, on connection: NWConnection) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func sendHTML(_ html: String, status: String, on connection: NWConnection) {
        let body = Data(html.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func sendBinary(_ body: Data, contentType: String, filename: String, on connection: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Disposition: attachment; filename=\"\(filename)\"\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private var unauthorizedPairHTML: String {
        """
        <!doctype html>
        <html lang="en">
        <head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Playback.mac Pair</title>
        <style>body{font-family:-apple-system,system-ui,sans-serif;background:#0d0e13;color:#f5f5f7;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:24px;text-align:center}.card{max-width:400px;background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.12);border-radius:20px;padding:24px}</style>
        </head><body><div class="card"><h2>Invalid Pairing Link</h2><p style="opacity:.75;font-size:14px">Re-scan the QR code shown in Playback.mac &rarr; Pair Phone / Cross-Device.</p></div></body></html>
        """
    }

    private func mobilePairingHTML(hostHeader: String) -> String {
        let macNameRaw = Host.current().localizedName ?? "Mac"
        let macName = macNameRaw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let baseURL = "http://\(hostHeader)"
        let endpoint = "\(baseURL)/v1/playback"
        let hostOnly = hostHeader.split(separator: ":").first.map(String.init) ?? (localAddresses.first ?? "127.0.0.1")
        let mdnsHost = ProcessInfo.processInfo.hostName
        let encMdns = mdnsHost.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? mdnsHost
        let encName = macNameRaw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? macNameRaw
        let deepLink = "playbacklink://pair?host=\(hostOnly)&port=\(port)&token=\(pairingToken)&mdns=\(encMdns)&name=\(encName)"
        let statusLine = lastConnectedDevice.map { "Last synced: \($0)" } ?? "Ready for live lyrics &amp; remote controls"
        let androidAppBlock = hasBundledAndroidCompanion ? """
        <div class="card">
          <h3>Android 1-Tap Setup</h3>
          <p class="muted">Install the lightweight Playback Link companion to sync Apple Music &amp; any player automatically with exact timestamps.</p>
          <a class="btn primary" href="/download/android?token=\(pairingToken)">Install Playback Link (.apk)</a>
          <a class="btn secondary" href="\(deepLink)">Auto-Pair Installed App</a>
        </div>
        """ : ""

        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <title>Playback.mac — Connect Phone</title>
        <style>
          :root{color-scheme:dark}
          body{margin:0;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;background:radial-gradient(circle at top right,#26163b,#0a0b10 60%);color:#f5f5f7;min-height:100vh;padding:20px 16px 40px;box-sizing:border-box}
          .wrap{max-width:460px;margin:0 auto;display:flex;flex-direction:column;gap:14px}
          .hero{text-align:center;padding:8px 4px}
          .badge{display:inline-flex;align-items:center;gap:6px;background:rgba(175,82,222,.18);border:1px solid rgba(175,82,222,.35);color:#e4bfff;padding:5px 12px;border-radius:999px;font-size:12px;font-weight:600}
          .dot{width:7px;height:7px;border-radius:50%;background:#30d158}
          h1{margin:12px 0 4px;font-size:22px;letter-spacing:-.02em}
          h3{margin:0 0 6px;font-size:15px}
          .muted{margin:0 0 12px;color:rgba(255,255,255,.68);font-size:13px;line-height:1.45}
          .card{background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.11);border-radius:18px;padding:16px;backdrop-filter:blur(16px)}
          .btn{display:block;width:100%;box-sizing:border-box;text-align:center;text-decoration:none;border:0;border-radius:12px;padding:12px 14px;font-size:14px;font-weight:600;cursor:pointer;margin-top:8px}
          .btn.primary{background:linear-gradient(135deg,#af52de,#5e5ce6);color:#fff}
          .btn.secondary{background:rgba(255,255,255,.1);color:#fff}
          .row{display:flex;align-items:center;justify-content:space-between;gap:8px;background:rgba(0,0,0,.28);border-radius:10px;padding:10px 12px;margin-top:8px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;word-break:break-all}
          .copy{flex-shrink:0;background:rgba(255,255,255,.14);color:#fff;border:0;border-radius:8px;padding:6px 10px;font-size:12px;font-weight:600;cursor:pointer}
          details{background:rgba(255,255,255,.04);border:1px solid rgba(255,255,255,.09);border-radius:14px;padding:12px 14px}
          summary{font-size:13.5px;font-weight:600;cursor:pointer}
          ol{margin:10px 0 0;padding-left:18px;font-size:13px;line-height:1.5;color:rgba(255,255,255,.82)}
          #test-result{margin-top:10px;font-size:13px;font-weight:600;text-align:center;min-height:18px}
        </style>
        </head>
        <body>
          <div class="wrap">
            <div class="hero">
              <div class="badge"><span class="dot"></span>Connected to \(macName)</div>
              <h1>Playback Link</h1>
              <p class="muted">\(statusLine)</p>
            </div>
            \(androidAppBlock)
            <div class="card">
              <h3>Quick Connection Check</h3>
              <p class="muted">Tap below to verify your phone can push tracks straight to Playback.mac on your Mac screen.</p>
              <button class="btn primary" onclick="sendTest()">Send Test Track to Mac</button>
              <div id="test-result"></div>
            </div>
            <div class="card">
              <h3>Ready-to-Copy Details</h3>
              <div class="row"><span id="ep">\(endpoint)</span><button class="copy" onclick="cp('ep',this)">Copy</button></div>
              <div class="row"><span id="tok">\(pairingToken)</span><button class="copy" onclick="cp('tok',this)">Copy</button></div>
            </div>
            <details>
              <summary>Android Apple Music (MacroDroid / Tasker)</summary>
              <ol>
                <li>Add Trigger: <strong>Notification Received</strong> from <strong>Apple Music</strong> (ongoing notifications enabled).</li>
                <li>Add Action: <strong>HTTP Request (POST)</strong> to the Endpoint above with header <code>X-Playback-Token: \(pairingToken)</code>.</li>
                <li>Set JSON body: <code>{"title":"[not_title]","artist":"[not_text]","duration":240,"position":0,"isPlaying":true,"deviceName":"Android","appName":"Apple Music"}</code></li>
              </ol>
            </details>
            <details>
              <summary>iPhone (Apple Shortcuts)</summary>
              <ol>
                <li>In Shortcuts &rarr; Automation, trigger when your Music app opens or plays.</li>
                <li>Use <strong>Get Contents of URL</strong> (POST JSON) to the Endpoint above with header <code>X-Playback-Token</code>.</li>
              </ol>
            </details>
          </div>
          <script>
            async function cp(id, btn){
              const txt = document.getElementById(id).textContent;
              try { await navigator.clipboard.writeText(txt); btn.textContent = 'Copied'; setTimeout(()=>btn.textContent='Copy', 1400); } catch(e){}
            }
            async function sendTest(){
              const out = document.getElementById('test-result');
              out.style.color = '#a1a1aa';
              out.textContent = 'Sending...';
              try {
                const res = await fetch('/v1/playback?token=\(pairingToken)', {
                  method: 'POST',
                  headers: {'Content-Type': 'application/json', 'X-Playback-Token': '\(pairingToken)'},
                  body: JSON.stringify({title:'Blinding Lights',artist:'The Weeknd',album:'After Hours',duration:200,position:28,isPlaying:true,deviceName:'Phone',appName:'Apple Music'})
                });
                if (res.ok) {
                  out.style.color = '#30d158';
                  out.textContent = 'Paired! Check Playback.mac on your Mac.';
                } else {
                  out.style.color = '#ff453a';
                  out.textContent = 'Failed: HTTP ' + res.status;
                }
              } catch (e) {
                out.style.color = '#ff453a';
                out.textContent = 'Network error: ' + e;
              }
            }
          </script>
        </body>
        </html>
        """
    }

    // MARK: - Helpers

    private nonisolated static func tryParseHTTPRequest(from data: Data) -> ParsedHTTPRequest? {
        guard let sepRange = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = data[..<sepRange.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return nil }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = sepRange.upperBound
        let available = data.count - bodyStart
        guard available >= contentLength else { return nil }

        let bodyEnd = bodyStart + contentLength
        let body = data[bodyStart..<bodyEnd]
        let leftover = bodyEnd < data.count ? Data(data[bodyEnd...]) : Data()

        return ParsedHTTPRequest(
            method: String(parts[0]).uppercased(),
            target: String(parts[1]),
            headers: headers,
            body: Data(body),
            leftoverData: leftover
        )
    }

    private static func generateToken() -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<6).compactMap { _ in chars.randomElement() })
    }

    private static func resolveLocalIPAddresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if !result.contains(ip) { result.append(ip) }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        let hostName = ProcessInfo.processInfo.hostName
        if !hostName.isEmpty && !result.contains(hostName) {
            result.append(hostName)
        }
        return result
    }
}

private struct ParsedHTTPRequest {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data
    let leftoverData: Data
}

// MARK: - RFC 6455 WebSocket Client

private final class WebSocketClient: @unchecked Sendable {
    let connection: NWConnection
    let queue: DispatchQueue
    var buffer: Data
    let onText: @Sendable (String) -> Void
    let onClose: @Sendable (ObjectIdentifier) -> Void
    private let lock = NSLock()
    private var closed = false

    var identifier: ObjectIdentifier { ObjectIdentifier(self) }

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        initialBuffer: Data,
        onText: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (ObjectIdentifier) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.buffer = initialBuffer
        self.onText = onText
        self.onClose = onClose
    }

    func startReading() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        queue.async { [weak self] in
            self?.drainFrames()
            self?.readMore()
        }
    }

    private func isClosed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func readMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed() else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainFrames()
            }
            if isComplete || error != nil {
                self.close()
            } else {
                self.readMore()
            }
        }
    }

    private func drainFrames() {
        while buffer.count >= 2 {
            let base = buffer.startIndex
            let b0 = buffer[base]
            let b1 = buffer[base + 1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var length = UInt64(b1 & 0x7F)
            var offset = 2

            if length == 126 {
                guard buffer.count >= offset + 2 else { return }
                length = (UInt64(buffer[base + offset]) << 8) | UInt64(buffer[base + offset + 1])
                offset += 2
            } else if length == 127 {
                guard buffer.count >= offset + 8 else { return }
                length = 0
                for i in 0..<8 {
                    length = (length << 8) | UInt64(buffer[base + offset + i])
                }
                offset += 8
            }

            guard length < 2_000_000 else { close(); return }
            let maskLen = masked ? 4 : 0
            let totalNeeded = offset + maskLen + Int(length)
            guard buffer.count >= totalNeeded else { return }

            var payload = Data(buffer[(base + offset + maskLen)..<(base + totalNeeded)])
            if masked {
                let maskStart = base + offset
                for i in 0..<payload.count {
                    payload[i] ^= buffer[maskStart + (i % 4)]
                }
            }
            buffer = Data(buffer.dropFirst(totalNeeded))

            switch opcode {
            case 0x1: // Text frame
                if let text = String(data: payload, encoding: .utf8) {
                    onText(text)
                }
            case 0x8: // Close
                close()
                return
            case 0x9: // Ping -> Pong
                sendFrame(opcode: 0xA, payload: payload)
            default:
                break
            }
        }
    }

    func sendText(_ text: String) {
        queue.async { [weak self] in
            self?.sendFrame(opcode: 0x1, payload: Data(text.utf8))
        }
    }

    func sendPing() {
        queue.async { [weak self] in
            self?.sendFrame(opcode: 0x9, payload: Data())
        }
    }

    private func sendFrame(opcode: UInt8, payload: Data) {
        guard !isClosed() else { return }
        var frame = Data([0x80 | opcode])
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 65_535 {
            frame.append(126)
            frame.append(UInt8((count >> 8) & 0xFF))
            frame.append(UInt8(count & 0xFF))
        } else {
            frame.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { [weak self] err in
            if err != nil {
                self?.close()
            }
        })
    }

    func close() {
        lock.lock()
        let alreadyClosed = closed
        closed = true
        lock.unlock()
        guard !alreadyClosed else { return }
        connection.cancel()
        onClose(identifier)
    }
}
