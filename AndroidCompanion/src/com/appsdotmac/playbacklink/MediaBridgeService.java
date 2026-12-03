package com.appsdotmac.playbacklink;

import android.app.Notification;
import android.content.ComponentName;
import android.content.Context;
import android.service.notification.StatusBarNotification;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.AudioManager;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.service.notification.NotificationListenerService;
import android.util.Base64;
import android.view.KeyEvent;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * Listens to active Android MediaSessions (Apple Music, Spotify, YouTube Music, etc.),
 * automatically follows the paired Mac across Wi-Fi network changes, streams exact millisecond
 * timestamps + metadata + artwork, and executes remote Play/Pause/Next/Previous/Seek commands.
 */
public final class MediaBridgeService extends NotificationListenerService {
    private static volatile MediaBridgeService activeInstance = null;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final ExecutorService ioPool = Executors.newSingleThreadExecutor();
    private final Map<String, String> appLabelCache = new HashMap<>();
    private final Set<String> executedCommandIds = new LinkedHashSet<>();

    private MediaSessionManager sessionManager;
    private MediaController activeController;
    private SimpleWebSocketClient wsClient;
    private MacDiscoveryHelper discoveryHelper;
    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback wifiCallback;

    private String lastArtworkSongKey = "";
    private String cachedArtworkBase64 = null;
    private String cachedArtworkURL = null;
    private boolean listenerReady = false;
    private boolean reconnectScheduled = false;
    private long lastPollTicks = 0L;
    private long lastAutoDiscoveryTicks = 0L;
    private long lastSessionScanTicks = 0L;

    private final MediaSessionManager.OnActiveSessionsChangedListener sessionsListener =
        controllers -> selectBestController(controllers);

    private final MediaController.Callback controllerCallback = new MediaController.Callback() {
        @Override
        public void onPlaybackStateChanged(PlaybackState state) {
            pushState(false);
        }

        @Override
        public void onMetadataChanged(MediaMetadata metadata) {
            pushState(true);
        }

        @Override
        public void onSessionDestroyed() {
            refreshActiveSessions();
        }
    };

    private final Runnable heartbeatRunnable = new Runnable() {
        @Override
        public void run() {
            if (!listenerReady) return;
            long nowTicks = SystemClock.elapsedRealtime();
            SimpleWebSocketClient client = wsClient;
            if (client != null && client.isConnected()) {
                if (nowTicks - lastPollTicks >= 15_000L) {
                    lastPollTicks = nowTicks;
                    ioPool.execute(client::sendPing);
                }
            } else {
                if (nowTicks - lastPollTicks >= 2000L) {
                    lastPollTicks = nowTicks;
                    if (!LinkConfig.getHost(MediaBridgeService.this).isEmpty()) {
                        reconnectWebSocket(false);
                        ioPool.execute(() -> pollCommandsHTTP());
                    }
                    maybeTriggerAutoDiscovery(false);
                }
            }
            pushHeartbeatIfPlaying();
            // Always heal session tracking if idle, paused, or overdue (every ~6s while playing).
            PlaybackState activeState = activeController != null ? activeController.getPlaybackState() : null;
            boolean currentlyPlaying = activeState != null && activeState.getState() == PlaybackState.STATE_PLAYING;
            if (activeController == null || !currentlyPlaying || nowTicks - lastSessionScanTicks >= 6000L) {
                lastSessionScanTicks = nowTicks;
                refreshActiveSessions();
            }
            handler.postDelayed(this, 2000L);
        }
    };

    public static boolean isServiceConnected() {
        return activeInstance != null && activeInstance.listenerReady;
    }

    public static void triggerReconnect() {
        MediaBridgeService inst = activeInstance;
        if (inst != null) {
            inst.handler.post(() -> inst.reconnectWebSocket(true));
        }
    }

    public static void triggerRediscover() {
        MediaBridgeService inst = activeInstance;
        if (inst != null) {
            inst.handler.post(() -> inst.maybeTriggerAutoDiscovery(true));
        }
    }

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        activeInstance = this;
        listenerReady = true;

        sessionManager = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
        if (sessionManager != null) {
            try {
                ComponentName cn = new ComponentName(this, MediaBridgeService.class);
                sessionManager.addOnActiveSessionsChangedListener(sessionsListener, cn);
            } catch (Exception ignored) {}
        }

        discoveryHelper = new MacDiscoveryHelper(this, this::handleDiscoveredMac);
        discoveryHelper.start();
        registerWiFiMonitor();

        refreshActiveSessions();
        reconnectWebSocket(true);
        handler.removeCallbacks(heartbeatRunnable);
        handler.postDelayed(heartbeatRunnable, 2000L);
    }

    @Override
    public void onListenerDisconnected() {
        listenerReady = false;
        handler.removeCallbacks(heartbeatRunnable);
        unregisterWiFiMonitor();
        if (sessionManager != null) {
            try { sessionManager.removeOnActiveSessionsChangedListener(sessionsListener); } catch (Exception ignored) {}
        }
        detachController();
        if (discoveryHelper != null) {
            discoveryHelper.stop();
        }
        closeWebSocket();
        if (activeInstance == this) {
            activeInstance = null;
        }
        super.onListenerDisconnected();
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        if (!listenerReady || sbn == null || sbn.getNotification() == null) return;
        Notification n = sbn.getNotification();
        boolean isMediaNotification = (n.extras != null && n.extras.containsKey(Notification.EXTRA_MEDIA_SESSION))
            || Notification.CATEGORY_TRANSPORT.equals(n.category);
        if (isMediaNotification) {
            handler.post(this::refreshActiveSessions);
        }
    }

    private void registerWiFiMonitor() {
        try {
            connectivityManager = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            if (connectivityManager == null) return;
            NetworkRequest req = new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build();
            wifiCallback = new ConnectivityManager.NetworkCallback() {
                @Override
                public void onAvailable(Network network) {
                    onNetworkChanged();
                }

                @Override
                public void onLinkPropertiesChanged(Network network, LinkProperties linkProperties) {
                    onNetworkChanged();
                }
            };
            connectivityManager.registerNetworkCallback(req, wifiCallback);
        } catch (Exception ignored) {}
    }

    private void unregisterWiFiMonitor() {
        try {
            if (connectivityManager != null && wifiCallback != null) {
                connectivityManager.unregisterNetworkCallback(wifiCallback);
            }
        } catch (Exception ignored) {}
        wifiCallback = null;
    }

    private void onNetworkChanged() {
        handler.post(() -> {
            if (!listenerReady) return;
            if (discoveryHelper != null) {
                discoveryHelper.restart();
            }
            // If current WebSocket isn't alive on this new network, find the Mac's new IP right away.
            if (wsClient == null || !wsClient.isConnected()) {
                maybeTriggerAutoDiscovery(true);
            } else {
                // Verify existing socket on network change; if stale, ping/probe heals it.
                ioPool.execute(() -> {
                    String host = LinkConfig.getHost(this);
                    int port = LinkConfig.getPort(this);
                    String token = LinkConfig.getToken(this);
                    if (!host.isEmpty() && !MacDiscoveryHelper.verifyPlaybackMac(host, port, token)) {
                        handler.post(() -> {
                            closeWebSocket();
                            maybeTriggerAutoDiscovery(true);
                        });
                    }
                });
            }
        });
    }

    private void handleDiscoveredMac(LinkConfig.DiscoveredMac mac) {
        ioPool.execute(() -> {
            String token = LinkConfig.getToken(this);
            // Verify token ownership before switching away from a configured host so shared Wi-Fi stays safe.
            if (!MacDiscoveryHelper.verifyPlaybackMac(mac.host, mac.port, token)) {
                return;
            }
            handler.post(() -> {
                if (LinkConfig.isWsConnected() && mac.host.equals(LinkConfig.getHost(this))) {
                    return;
                }
                LinkConfig.updateHostPort(this, mac.host, mac.port);
                reconnectWebSocket(true);
            });
        });
    }

    private void maybeTriggerAutoDiscovery(boolean force) {
        if (!listenerReady || !LinkConfig.isEnabled(this) || LinkConfig.isWsConnected()) return;
        long now = SystemClock.elapsedRealtime();
        if (!force && now - lastAutoDiscoveryTicks < 10_000L) return;
        lastAutoDiscoveryTicks = now;

        LinkConfig.setConnectionState(false, "Finding your Mac on this Wi-Fi…");
        if (discoveryHelper != null) {
            discoveryHelper.restart();
            discoveryHelper.findPairedMacAsync(
                LinkConfig.getPort(this),
                LinkConfig.getToken(this),
                LinkConfig.getMdnsHost(this)
            );
        }
    }

    private void refreshActiveSessions() {
        if (sessionManager == null) {
            sessionManager = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
        }
        if (sessionManager == null) return;
        try {
            ComponentName cn = new ComponentName(this, MediaBridgeService.class);
            selectBestController(sessionManager.getActiveSessions(cn));
        } catch (Exception ignored) {}
    }

    private void selectBestController(List<MediaController> controllers) {
        MediaController best = null;
        int bestRank = -1;
        if (controllers != null) {
            for (MediaController c : controllers) {
                PlaybackState st = c.getPlaybackState();
                int state = st != null ? st.getState() : PlaybackState.STATE_NONE;
                MediaMetadata m = c.getMetadata();
                boolean hasTitle = m != null && !safeStr(m.getString(MediaMetadata.METADATA_KEY_TITLE)).isEmpty();
                int rank = 0;
                if (state == PlaybackState.STATE_PLAYING) {
                    rank = hasTitle ? 4 : 3;
                } else if (state == PlaybackState.STATE_PAUSED || state == PlaybackState.STATE_BUFFERING) {
                    rank = hasTitle ? 2 : 1;
                }
                if (rank > bestRank) {
                    bestRank = rank;
                    best = c;
                }
            }
            if (best == null && !controllers.isEmpty()) {
                best = controllers.get(0);
            }
        }

        if (best != null && activeController != null
            && best.getSessionToken() != null
            && best.getSessionToken().equals(activeController.getSessionToken())) {
            PlaybackState st = best.getPlaybackState();
            if (st != null && st.getState() == PlaybackState.STATE_PLAYING) {
                pushState(false);
            }
            return;
        }

        detachController();
        activeController = best;
        if (activeController != null) {
            activeController.registerCallback(controllerCallback, handler);
            pushState(true);
        } else {
            LinkConfig.setNowPlayingSummary("Nothing playing on Android");
            sendDisconnect();
        }
    }

    private void detachController() {
        if (activeController != null) {
            try { activeController.unregisterCallback(controllerCallback); } catch (Exception ignored) {}
            activeController = null;
        }
    }

    private void pushHeartbeatIfPlaying() {
        MediaController c = activeController;
        if (c == null) return;
        PlaybackState st = c.getPlaybackState();
        if (st != null && st.getState() == PlaybackState.STATE_PLAYING) {
            pushState(false);
        }
    }

    private void pushState(boolean includeArtworkIfNew) {
        if (!LinkConfig.isEnabled(this)) return;
        MediaController c = activeController;
        if (c == null) return;

        MediaMetadata meta = c.getMetadata();
        if (meta == null) return;

        String title = safeStr(meta.getString(MediaMetadata.METADATA_KEY_TITLE));
        if (title.isEmpty()) return;
        String artist = safeStr(meta.getString(MediaMetadata.METADATA_KEY_ARTIST));
        if (artist.isEmpty()) artist = safeStr(meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST));
        String album = safeStr(meta.getString(MediaMetadata.METADATA_KEY_ALBUM));
        long durMs = Math.max(0L, meta.getLong(MediaMetadata.METADATA_KEY_DURATION));

        PlaybackState ps = c.getPlaybackState();
        boolean isPlaying = ps != null && ps.getState() == PlaybackState.STATE_PLAYING;
        double posSec = computeCurrentPositionSeconds(ps, durMs);

        String appName = resolveAppLabel(c.getPackageName());
        String deviceName = Build.MODEL != null && !Build.MODEL.isEmpty() ? Build.MODEL : "Android";

        LinkConfig.setNowPlayingSummary((isPlaying ? "Playing: " : "Paused: ") + title + (artist.isEmpty() ? "" : " — " + artist) + " (" + appName + ")");

        String songKey = title + "|" + artist + "|" + album;
        String artworkBase64ToSend = null;
        String artworkURLToSend = null;

        if (!songKey.equals(lastArtworkSongKey)) {
            lastArtworkSongKey = songKey;
            cachedArtworkBase64 = null;
            cachedArtworkURL = null;
        }

        if (cachedArtworkBase64 == null && cachedArtworkURL == null) {
            cachedArtworkBase64 = extractArtworkBase64(meta);
            if (cachedArtworkBase64 != null) {
                artworkBase64ToSend = cachedArtworkBase64;
            } else {
                String uriStr = extractArtworkURL(meta);
                if (uriStr != null && (uriStr.startsWith("http://") || uriStr.startsWith("https://"))) {
                    cachedArtworkURL = uriStr;
                    artworkURLToSend = uriStr;
                }
            }
        } else if (includeArtworkIfNew) {
            artworkBase64ToSend = cachedArtworkBase64;
            artworkURLToSend = cachedArtworkURL;
        }

        final String finalArtist = artist;
        final String finalAlbum = album;
        final String finalArtBase64 = artworkBase64ToSend;
        final String finalArtURL = artworkURLToSend;

        ioPool.execute(() -> {
            try {
                JSONObject json = new JSONObject();
                json.put("type", "state");
                json.put("title", title);
                json.put("artist", finalArtist);
                json.put("album", finalAlbum);
                json.put("duration", durMs / 1000.0);
                json.put("position", posSec);
                json.put("isPlaying", isPlaying);
                json.put("deviceName", deviceName);
                json.put("appName", appName);
                if (finalArtBase64 != null && !finalArtBase64.isEmpty()) {
                    json.put("artworkBase64", finalArtBase64);
                }
                if (finalArtURL != null && !finalArtURL.isEmpty()) {
                    json.put("artworkURL", finalArtURL);
                }

                String body = json.toString();
                SimpleWebSocketClient client = wsClient;
                if (client != null && client.isConnected() && client.sendText(body)) {
                    return;
                }
                postPlaybackHTTP(body);
            } catch (Exception ignored) {}
        });
    }

    private void sendDisconnect() {
        ioPool.execute(() -> {
            try {
                String body = "{\"type\":\"disconnect\"}";
                SimpleWebSocketClient client = wsClient;
                if (client != null && client.isConnected() && client.sendText(body)) {
                    return;
                }
                String host = LinkConfig.getHost(this);
                if (host.isEmpty()) return;
                int port = LinkConfig.getPort(this);
                String token = LinkConfig.getToken(this);
                URL url = new URL("http://" + host + ":" + port + "/v1/disconnect");
                HttpURLConnection conn = (HttpURLConnection) url.openConnection();
                conn.setRequestMethod("POST");
                conn.setConnectTimeout(3000);
                conn.setReadTimeout(3000);
                if (!token.isEmpty()) conn.setRequestProperty("X-Playback-Token", token);
                conn.getResponseCode();
                conn.disconnect();
            } catch (Exception ignored) {}
        });
    }

    private void postPlaybackHTTP(String jsonBody) {
        String host = LinkConfig.getHost(this);
        if (host.isEmpty()) {
            handler.post(() -> maybeTriggerAutoDiscovery(false));
            return;
        }
        int port = LinkConfig.getPort(this);
        String token = LinkConfig.getToken(this);

        HttpURLConnection conn = null;
        try {
            URL url = new URL("http://" + host + ":" + port + "/v1/playback");
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(2500);
            conn.setReadTimeout(2500);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            if (!token.isEmpty()) {
                conn.setRequestProperty("X-Playback-Token", token);
            }
            byte[] bytes = jsonBody.getBytes(StandardCharsets.UTF_8);
            try (OutputStream os = conn.getOutputStream()) {
                os.write(bytes);
            }
            int code = conn.getResponseCode();
            if (code == 200) {
                LinkConfig.setConnectionState(true, "Synced with Mac (" + host + ")");
                String respStr = readStream(conn.getInputStream());
                handleHTTPCommandArray(respStr, "pendingCommands");
                if (wsClient == null || !wsClient.isConnected()) {
                    handler.post(() -> reconnectWebSocket(false));
                }
            } else if (code == 401) {
                LinkConfig.setConnectionState(false, "Invalid pairing token (re-scan QR)");
            }
        } catch (Exception e) {
            LinkConfig.setConnectionState(false, "Searching for Mac on this Wi-Fi…");
            handler.post(() -> maybeTriggerAutoDiscovery(false));
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private void pollCommandsHTTP() {
        String host = LinkConfig.getHost(this);
        if (host.isEmpty()) return;
        int port = LinkConfig.getPort(this);
        String token = LinkConfig.getToken(this);

        HttpURLConnection conn = null;
        try {
            URL url = new URL("http://" + host + ":" + port + "/v1/commands");
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("GET");
            conn.setConnectTimeout(2500);
            conn.setReadTimeout(2500);
            if (!token.isEmpty()) {
                conn.setRequestProperty("X-Playback-Token", token);
            }
            if (conn.getResponseCode() == 200) {
                String respStr = readStream(conn.getInputStream());
                handleHTTPCommandArray(respStr, "commands");
            }
        } catch (Exception ignored) {
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private void handleHTTPCommandArray(String jsonText, String field) {
        if (jsonText == null || jsonText.isEmpty()) return;
        try {
            JSONObject obj = new JSONObject(jsonText);
            JSONArray arr = obj.optJSONArray(field);
            if (arr == null) return;
            for (int i = 0; i < arr.length(); i++) {
                JSONObject item = arr.optJSONObject(i);
                if (item != null) {
                    executeRemoteCommand(
                        item.optString("id", ""),
                        item.optString("command"),
                        item.optDouble("position", -1)
                    );
                }
            }
        } catch (Exception ignored) {}
    }

    private void reconnectWebSocket(boolean forceReplace) {
        if (!forceReplace && wsClient != null && wsClient.isConnected()) return;
        closeWebSocket();
        if (!listenerReady || !LinkConfig.isEnabled(this)) return;

        String host = LinkConfig.getHost(this);
        int port = LinkConfig.getPort(this);
        String token = LinkConfig.getToken(this);

        if (host.isEmpty()) {
            maybeTriggerAutoDiscovery(true);
            return;
        }

        LinkConfig.setConnectionState(false, "Connecting to " + host + "…");
        String query = token.isEmpty() ? "" : "?token=" + urlEncode(token);
        SimpleWebSocketClient client = new SimpleWebSocketClient(
            host,
            port,
            "/v1/ws" + query,
            token,
            new SimpleWebSocketClient.Listener() {
                @Override
                public void onOpen() {
                    LinkConfig.setConnectionState(true, "Connected to Mac (" + host + ")");
                    if (discoveryHelper != null) discoveryHelper.releaseMulticastLock();
                    try {
                        JSONObject hello = new JSONObject();
                        hello.put("type", "hello");
                        hello.put("deviceName", Build.MODEL != null && !Build.MODEL.isEmpty() ? Build.MODEL : "Android");
                        SimpleWebSocketClient active = wsClient;
                        if (active != null) active.sendText(hello.toString());
                    } catch (Exception ignored) {}
                    handler.post(() -> {
                        refreshActiveSessions();
                        pushState(true);
                    });
                }

                @Override
                public void onText(String text) {
                    handleRemoteCommandJSON(text);
                }

                @Override
                public void onClose(String reason) {
                    LinkConfig.setConnectionState(false, "Searching for Mac on this Wi-Fi…");
                    scheduleReconnect();
                }
            }
        );
        wsClient = client;
        client.connectAsync();
    }

    private void scheduleReconnect() {
        handler.post(() -> {
            if (!listenerReady || reconnectScheduled) return;
            reconnectScheduled = true;
            handler.postDelayed(() -> {
                reconnectScheduled = false;
                if (listenerReady && (wsClient == null || !wsClient.isConnected())) {
                    maybeTriggerAutoDiscovery(false);
                    reconnectWebSocket(false);
                }
            }, 3500L);
        });
    }

    private void closeWebSocket() {
        SimpleWebSocketClient c = wsClient;
        wsClient = null;
        if (c != null) {
            c.close("Replacing socket");
        }
    }

    private void handleRemoteCommandJSON(String rawJson) {
        try {
            JSONObject obj = new JSONObject(rawJson);
            if (!"command".equals(obj.optString("type"))) return;
            String id = obj.optString("id", "");
            String cmd = obj.optString("command");
            double posSec = obj.optDouble("position", -1);
            executeRemoteCommand(id, cmd, posSec);
        } catch (Exception ignored) {}
    }

    private void executeRemoteCommand(String id, String cmd, double posSec) {
        if (cmd == null || cmd.isEmpty()) return;
        handler.post(() -> {
            if (id != null && !id.isEmpty()) {
                if (!executedCommandIds.add(id)) {
                    return;
                }
                while (executedCommandIds.size() > 32) {
                    String oldest = executedCommandIds.iterator().next();
                    executedCommandIds.remove(oldest);
                }
            }

            if (activeController == null || activeController.getPlaybackState() == null) {
                refreshActiveSessions();
            }
            MediaController c = activeController;
            String targetName = c != null ? resolveAppLabel(c.getPackageName()) : "Media Keys";
            if (c != null) {
                MediaController.TransportControls tc = c.getTransportControls();
                switch (cmd) {
                    case "play":
                        tc.play();
                        break;
                    case "pause":
                        tc.pause();
                        break;
                    case "playpause":
                        PlaybackState ps = c.getPlaybackState();
                        if (ps != null && ps.getState() == PlaybackState.STATE_PLAYING) {
                            tc.pause();
                        } else {
                            tc.play();
                        }
                        break;
                    case "next":
                        tc.skipToNext();
                        break;
                    case "previous":
                        tc.skipToPrevious();
                        break;
                    case "seek":
                        if (posSec >= 0) {
                            tc.seekTo((long) (posSec * 1000.0));
                        }
                        break;
                    default:
                        break;
                }
            } else {
                dispatchMediaKeyFallback(cmd);
            }

            String cmdDesc = cmd;
            if ("seek".equals(cmd) && posSec >= 0) {
                int s = (int) Math.max(0, posSec);
                cmdDesc = String.format(Locale.US, "seek %d:%02d", s / 60, s % 60);
            }
            LinkConfig.setLastCommandText("Remote command: " + cmdDesc + " -> " + targetName);
            handler.postDelayed(() -> pushState(false), 300L);
        });
    }

    private void dispatchMediaKeyFallback(String cmd) {
        AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
        if (am == null) return;
        int keyCode;
        switch (cmd) {
            case "play": keyCode = KeyEvent.KEYCODE_MEDIA_PLAY; break;
            case "pause": keyCode = KeyEvent.KEYCODE_MEDIA_PAUSE; break;
            case "playpause": keyCode = KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE; break;
            case "next": keyCode = KeyEvent.KEYCODE_MEDIA_NEXT; break;
            case "previous": keyCode = KeyEvent.KEYCODE_MEDIA_PREVIOUS; break;
            default: return;
        }
        long now = SystemClock.uptimeMillis();
        am.dispatchMediaKeyEvent(new KeyEvent(now, now, KeyEvent.ACTION_DOWN, keyCode, 0));
        am.dispatchMediaKeyEvent(new KeyEvent(now, now, KeyEvent.ACTION_UP, keyCode, 0));
    }

    private static double computeCurrentPositionSeconds(PlaybackState ps, long durMs) {
        if (ps == null) return 0.0;
        long posMs = ps.getPosition();
        if (posMs < 0) posMs = 0;
        if (ps.getState() == PlaybackState.STATE_PLAYING && ps.getLastPositionUpdateTime() > 0) {
            long delta = SystemClock.elapsedRealtime() - ps.getLastPositionUpdateTime();
            float speed = ps.getPlaybackSpeed() > 0f ? ps.getPlaybackSpeed() : 1.0f;
            posMs += (long) (delta * speed);
        }
        if (durMs > 0 && posMs > durMs) posMs = durMs;
        return Math.max(0.0, posMs / 1000.0);
    }

    private String resolveAppLabel(String pkg) {
        if (pkg == null || pkg.isEmpty()) return "Music";
        if (pkg.contains("apple.android.music")) return "Apple Music";
        if (pkg.contains("spotify")) return "Spotify";
        if (pkg.contains("youtube.music")) return "YouTube Music";
        String cached = appLabelCache.get(pkg);
        if (cached != null) return cached;
        try {
            CharSequence label = getPackageManager().getApplicationLabel(
                getPackageManager().getApplicationInfo(pkg, 0)
            );
            String s = label != null ? label.toString() : pkg;
            appLabelCache.put(pkg, s);
            return s;
        } catch (Exception e) {
            return pkg;
        }
    }

    private String extractArtworkURL(MediaMetadata meta) {
        String u = safeStr(meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI));
        if (u.isEmpty()) u = safeStr(meta.getString(MediaMetadata.METADATA_KEY_ART_URI));
        if (u.isEmpty()) u = safeStr(meta.getString(MediaMetadata.METADATA_KEY_DISPLAY_ICON_URI));
        return u.isEmpty() ? null : u;
    }

    private String extractArtworkBase64(MediaMetadata meta) {
        Bitmap bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
        if (bmp == null) bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_ART);
        if (bmp == null) bmp = meta.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON);
        if (bmp == null) {
            String uriStr = extractArtworkURL(meta);
            if (uriStr != null && uriStr.startsWith("content://")) {
                try (InputStream is = getContentResolver().openInputStream(Uri.parse(uriStr))) {
                    if (is != null) {
                        bmp = BitmapFactory.decodeStream(is);
                    }
                } catch (Exception ignored) {}
            }
        }
        if (bmp == null) return null;
        try {
            int maxDim = 96;
            int w = bmp.getWidth();
            int h = bmp.getHeight();
            Bitmap scaled = bmp;
            if (w > maxDim || h > maxDim) {
                float scale = Math.min((float) maxDim / Math.max(1, w), (float) maxDim / Math.max(1, h));
                scaled = Bitmap.createScaledBitmap(bmp, Math.max(1, Math.round(w * scale)), Math.max(1, Math.round(h * scale)), true);
            }
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            scaled.compress(Bitmap.CompressFormat.JPEG, 78, baos);
            if (scaled != bmp) scaled.recycle();
            return Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP);
        } catch (Exception e) {
            return null;
        }
    }

    private static String readStream(InputStream is) {
        if (is == null) return "";
        try {
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            byte[] buf = new byte[1024];
            int r;
            while ((r = is.read(buf)) != -1) {
                baos.write(buf, 0, r);
            }
            return baos.toString(StandardCharsets.UTF_8.name());
        } catch (Exception e) {
            return "";
        }
    }

    private static String safeStr(String s) {
        return s == null ? "" : s.trim();
    }

    private static String urlEncode(String s) {
        try {
            return URLEncoder.encode(s, StandardCharsets.UTF_8.name());
        } catch (Exception e) {
            return s;
        }
    }
}
