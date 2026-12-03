package com.appsdotmac.playbacklink;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.util.Log;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.Enumeration;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import org.json.JSONObject;

/**
 * Discovers Playback.mac automatically across Wi-Fi changes using:
 *  1) Saved mDNS (.local) hostname resolution
 *  2) Bonjour/NSD (_playback-mac._tcp.) with WifiManager.MulticastLock
 *  3) Fast /24 Wi-Fi subnet scan fallback (works even when school/hotel Wi-Fi blocks multicast)
 */
public final class MacDiscoveryHelper {
    private static final String TAG = "PlaybackMacDiscovery";
    private static final String SERVICE_TYPE = "_playback-mac._tcp.";

    public interface Callback {
        void onMacDiscovered(LinkConfig.DiscoveredMac mac);
    }

    private final Context appContext;
    private final NsdManager nsdManager;
    private final WifiManager wifiManager;
    private final Callback callback;
    private NsdManager.DiscoveryListener discoveryListener;
    private WifiManager.MulticastLock multicastLock;
    private boolean discovering = false;
    private final AtomicBoolean subnetScanRunning = new AtomicBoolean(false);

    public MacDiscoveryHelper(Context ctx, Callback callback) {
        this.appContext = ctx.getApplicationContext();
        this.nsdManager = (NsdManager) appContext.getSystemService(Context.NSD_SERVICE);
        this.wifiManager = (WifiManager) appContext.getSystemService(Context.WIFI_SERVICE);
        this.callback = callback;
    }

    public synchronized void start() {
        if (discovering || nsdManager == null) return;
        acquireMulticastLock();

        discoveryListener = new NsdManager.DiscoveryListener() {
            @Override
            public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                discovering = false;
                releaseMulticastLock();
            }

            @Override
            public void onStopDiscoveryFailed(String serviceType, int errorCode) {
                discovering = false;
                releaseMulticastLock();
            }

            @Override
            public void onDiscoveryStarted(String serviceType) {
                discovering = true;
            }

            @Override
            public void onDiscoveryStopped(String serviceType) {
                discovering = false;
                releaseMulticastLock();
            }

            @Override
            public void onServiceFound(NsdServiceInfo serviceInfo) {
                if (!serviceInfo.getServiceType().contains("_playback-mac")) return;
                try {
                    nsdManager.resolveService(serviceInfo, new NsdManager.ResolveListener() {
                        @Override
                        public void onResolveFailed(NsdServiceInfo si, int errorCode) {
                            Log.d(TAG, "Resolve failed: " + errorCode);
                        }

                        @Override
                        public void onServiceResolved(NsdServiceInfo si) {
                            InetAddress hostAddr = si.getHost();
                            if (hostAddr == null) return;
                            String hostStr = hostAddr.getHostAddress();
                            if (hostAddr instanceof Inet4Address && hostStr != null) {
                                LinkConfig.DiscoveredMac mac = new LinkConfig.DiscoveredMac(
                                    si.getServiceName(),
                                    hostStr,
                                    si.getPort()
                                );
                                LinkConfig.addOrUpdateDiscoveredMac(mac);
                                if (callback != null) callback.onMacDiscovered(mac);
                            }
                        }
                    });
                } catch (Exception ignored) {}
            }

            @Override
            public void onServiceLost(NsdServiceInfo serviceInfo) {}
        };

        try {
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
        } catch (Exception e) {
            discovering = false;
            releaseMulticastLock();
        }
    }

    public synchronized void stop() {
        releaseMulticastLock();
        if (!discovering || nsdManager == null || discoveryListener == null) return;
        try {
            nsdManager.stopServiceDiscovery(discoveryListener);
        } catch (Exception ignored) {}
        discovering = false;
    }

    public synchronized void restart() {
        stop();
        start();
    }

    public synchronized void releaseMulticastLock() {
        try {
            if (multicastLock != null && multicastLock.isHeld()) {
                multicastLock.release();
            }
        } catch (Exception ignored) {}
    }

    private synchronized void acquireMulticastLock() {
        try {
            if (wifiManager == null) return;
            if (multicastLock == null) {
                multicastLock = wifiManager.createMulticastLock("PlaybackLinkNSD");
                multicastLock.setReferenceCounted(false);
            }
            if (!multicastLock.isHeld()) {
                multicastLock.acquire();
            }
        } catch (Exception ignored) {}
    }

    /**
     * Resolves saved mDNS hostname first, then scans the local /24 Wi-Fi subnet in parallel
     * verifying both app identity ("Playback.mac") and pairing token ownership.
     */
    public void findPairedMacAsync(int preferredPort, String token, String mdnsHost) {
        if (!subnetScanRunning.compareAndSet(false, true)) return;

        new Thread(() -> {
            try {
                // 1. Try saved .local mDNS hostname resolution
                if (mdnsHost != null && !mdnsHost.isEmpty()) {
                    try {
                        InetAddress[] addrs = InetAddress.getAllByName(mdnsHost);
                        for (InetAddress addr : addrs) {
                            if (addr instanceof Inet4Address && addr.getHostAddress() != null) {
                                String ip = addr.getHostAddress();
                                if (verifyPlaybackMac(ip, preferredPort, token)) {
                                    LinkConfig.DiscoveredMac mac = new LinkConfig.DiscoveredMac(mdnsHost, ip, preferredPort);
                                    LinkConfig.addOrUpdateDiscoveredMac(mac);
                                    if (callback != null) callback.onMacDiscovered(mac);
                                    return;
                                }
                            }
                        }
                    } catch (Exception ignored) {}
                }

                // 2. Determine local Wi-Fi IPv4 /24 prefix and probe in parallel
                String localIP = findLocalWiFiIPv4();
                if (localIP == null) return;
                int lastDot = localIP.lastIndexOf('.');
                if (lastDot <= 0) return;
                String prefix = localIP.substring(0, lastDot + 1);

                AtomicBoolean found = new AtomicBoolean(false);
                ExecutorService pool = Executors.newFixedThreadPool(32);
                int portToProbe = preferredPort > 0 ? preferredPort : 48291;

                for (int hostNum = 1; hostNum <= 254; hostNum++) {
                    final String candidateIP = prefix + hostNum;
                    if (candidateIP.equals(localIP)) continue;

                    pool.execute(() -> {
                        if (found.get()) return;
                        try (Socket s = new Socket()) {
                            s.connect(new InetSocketAddress(candidateIP, portToProbe), 280);
                        } catch (Exception e) {
                            return;
                        }
                        if (found.get()) return;
                        if (verifyPlaybackMac(candidateIP, portToProbe, token)) {
                            if (found.compareAndSet(false, true)) {
                                String label = LinkConfig.getMacNamePref(appContext);
                                LinkConfig.DiscoveredMac mac = new LinkConfig.DiscoveredMac(
                                    label.isEmpty() ? "Playback.mac" : label,
                                    candidateIP,
                                    portToProbe
                                );
                                LinkConfig.addOrUpdateDiscoveredMac(mac);
                                if (callback != null) callback.onMacDiscovered(mac);
                            }
                        }
                    });
                }

                pool.shutdown();
                pool.awaitTermination(4500, TimeUnit.MILLISECONDS);
                pool.shutdownNow();
            } catch (Exception ignored) {
            } finally {
                subnetScanRunning.set(false);
            }
        }, "PlaybackSubnetScan").start();
    }

    public static boolean verifyPlaybackMac(String ip, int port, String token) {
        HttpURLConnection conn = null;
        try {
            String query = (token != null && !token.isEmpty())
                ? "?token=" + URLEncoder.encode(token, StandardCharsets.UTF_8.name())
                : "";
            URL url = new URL("http://" + ip + ":" + port + "/v1/ping" + query);
            conn = (HttpURLConnection) url.openConnection();
            conn.setConnectTimeout(600);
            conn.setReadTimeout(700);
            if (token != null && !token.isEmpty()) {
                conn.setRequestProperty("X-Playback-Token", token);
            }
            if (conn.getResponseCode() != 200) return false;

            InputStream is = conn.getInputStream();
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            byte[] buf = new byte[512];
            int r;
            while ((r = is.read(buf)) != -1) {
                baos.write(buf, 0, r);
            }
            JSONObject obj = new JSONObject(baos.toString(StandardCharsets.UTF_8.name()));
            if (!"Playback.mac".equals(obj.optString("app"))) return false;
            return obj.optBoolean("paired", token == null || token.isEmpty());
        } catch (Exception e) {
            return false;
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private static String findLocalWiFiIPv4() {
        try {
            String fallback = null;
            Enumeration<NetworkInterface> ifaces = NetworkInterface.getNetworkInterfaces();
            if (ifaces == null) return null;
            for (NetworkInterface nif : Collections.list(ifaces)) {
                if (!nif.isUp() || nif.isLoopback() || nif.isVirtual()) continue;
                String name = nif.getName().toLowerCase();
                for (InetAddress addr : Collections.list(nif.getInetAddresses())) {
                    if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                        String ip = addr.getHostAddress();
                        if (ip == null) continue;
                        if (name.startsWith("wlan") || name.startsWith("wifi")) {
                            return ip;
                        }
                        if (fallback == null) fallback = ip;
                    }
                }
            }
            return fallback;
        } catch (Exception e) {
            return null;
        }
    }
}
