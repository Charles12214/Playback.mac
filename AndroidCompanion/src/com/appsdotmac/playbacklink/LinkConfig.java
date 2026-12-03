package com.appsdotmac.playbacklink;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

public final class LinkConfig {
    private static final String PREFS = "playback_link_prefs";
    private static final String KEY_HOST = "host";
    private static final String KEY_PORT = "port";
    private static final String KEY_TOKEN = "token";
    private static final String KEY_ENABLED = "enabled";
    private static final String KEY_MDNS_HOST = "mdns_host";
    private static final String KEY_MAC_NAME = "mac_name";

    public static final class DiscoveredMac {
        public final String name;
        public final String host;
        public final int port;

        public DiscoveredMac(String name, String host, int port) {
            this.name = name;
            this.host = host;
            this.port = port;
        }
    }

    public interface StateListener {
        void onStateChanged();
    }

    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final CopyOnWriteArrayList<StateListener> LISTENERS = new CopyOnWriteArrayList<>();

    private static volatile boolean wsConnected = false;
    private static volatile String statusText = "Waiting for Mac pairing";
    private static volatile String nowPlayingSummary = "Play music in Apple Music, Spotify, or YouTube Music";
    private static volatile String lastCommandText = "";
    private static volatile String macName = "";
    private static final List<DiscoveredMac> DISCOVERED = new ArrayList<>();

    public static void addListener(StateListener l) {
        if (l != null && !LISTENERS.contains(l)) LISTENERS.add(l);
    }

    public static void removeListener(StateListener l) {
        LISTENERS.remove(l);
    }

    private static void notifyListeners() {
        MAIN.post(() -> {
            for (StateListener l : LISTENERS) {
                l.onStateChanged();
            }
        });
    }

    public static String getHost(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_HOST, "").trim();
    }

    public static int getPort(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getInt(KEY_PORT, 48291);
    }

    public static String getToken(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_TOKEN, "").trim();
    }

    public static String getMdnsHost(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_MDNS_HOST, "").trim();
    }

    public static String getMacNamePref(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_MAC_NAME, "").trim();
    }

    public static boolean isEnabled(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_ENABLED, true);
    }

    public static void saveConnection(Context ctx, String host, int port, String token) {
        SharedPreferences.Editor ed = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit();
        ed.putString(KEY_HOST, host == null ? "" : host.trim());
        ed.putInt(KEY_PORT, port > 0 ? port : 48291);
        ed.putString(KEY_TOKEN, token == null ? "" : token.trim());
        ed.putBoolean(KEY_ENABLED, true);
        ed.apply();
        notifyListeners();
    }

    public static void saveMacIdentity(Context ctx, String mdnsHost, String displayMacName) {
        SharedPreferences.Editor ed = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit();
        if (mdnsHost != null && !mdnsHost.trim().isEmpty()) {
            ed.putString(KEY_MDNS_HOST, mdnsHost.trim());
        }
        if (displayMacName != null && !displayMacName.trim().isEmpty()) {
            ed.putString(KEY_MAC_NAME, displayMacName.trim());
        }
        ed.apply();
    }

    public static void updateHostPort(Context ctx, String host, int port) {
        if (host == null || host.trim().isEmpty()) return;
        SharedPreferences.Editor ed = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit();
        ed.putString(KEY_HOST, host.trim());
        if (port > 0) {
            ed.putInt(KEY_PORT, port);
        }
        ed.apply();
        notifyListeners();
    }

    public static void setEnabled(Context ctx, boolean enabled) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_ENABLED, enabled).apply();
        notifyListeners();
    }

    public static boolean isWsConnected() {
        return wsConnected;
    }

    public static String getStatusText() {
        return statusText;
    }

    public static String getNowPlayingSummary() {
        return nowPlayingSummary;
    }

    public static String getLastCommandText() {
        return lastCommandText;
    }

    public static void setLastCommandText(String text) {
        lastCommandText = text == null ? "" : text;
        notifyListeners();
    }

    public static String getMacName() {
        return macName;
    }

    public static synchronized List<DiscoveredMac> getDiscoveredMacs() {
        return new ArrayList<>(DISCOVERED);
    }

    public static void setConnectionState(boolean connected, String status) {
        wsConnected = connected;
        if (status != null) statusText = status;
        notifyListeners();
    }

    public static void setNowPlayingSummary(String summary) {
        if (summary != null) statusOrTrackNotify(summary);
    }

    private static void statusOrTrackNotify(String summary) {
        nowPlayingSummary = summary;
        notifyListeners();
    }

    public static void setMacName(String name) {
        macName = name == null ? "" : name;
        notifyListeners();
    }

    public static synchronized void addOrUpdateDiscoveredMac(DiscoveredMac mac) {
        for (int i = 0; i < DISCOVERED.size(); i++) {
            DiscoveredMac existing = DISCOVERED.get(i);
            if (existing.host.equals(mac.host) && existing.port == mac.port) {
                DISCOVERED.set(i, mac);
                notifyListeners();
                return;
            }
        }
        DISCOVERED.add(mac);
        notifyListeners();
    }
}
