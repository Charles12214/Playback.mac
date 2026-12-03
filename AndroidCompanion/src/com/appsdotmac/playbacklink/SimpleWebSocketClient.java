package com.appsdotmac.playbacklink;

import android.util.Base64;
import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;

/**
 * Pure JDK RFC 6455 WebSocket client over java.net.Socket so the APK needs zero third-party dependencies.
 */
public final class SimpleWebSocketClient {
    public interface Listener {
        void onOpen();
        void onText(String text);
        void onClose(String reason);
    }

    private final String host;
    private final int port;
    private final String pathAndQuery;
    private final String token;
    private final Listener listener;
    private final SecureRandom random = new SecureRandom();
    private final Object writeLock = new Object();

    private volatile Socket socket;
    private volatile OutputStream out;
    private volatile boolean running = false;
    private volatile boolean handshakeComplete = false;

    public SimpleWebSocketClient(String host, int port, String pathAndQuery, String token, Listener listener) {
        this.host = host;
        this.port = port;
        this.pathAndQuery = pathAndQuery;
        this.token = token;
        this.listener = listener;
    }

    public boolean isConnected() {
        return running && handshakeComplete && socket != null && !socket.isClosed();
    }

    public void connectAsync() {
        if (running) return;
        running = true;
        new Thread(() -> {
            try {
                Socket s = new Socket();
                s.connect(new InetSocketAddress(host, port), 5000);
                s.setTcpNoDelay(true);
                s.setKeepAlive(true);
                s.setSoTimeout(0);
                socket = s;

                BufferedInputStream in = new BufferedInputStream(s.getInputStream());
                OutputStream os = s.getOutputStream();
                out = os;

                byte[] keyBytes = new byte[16];
                random.nextBytes(keyBytes);
                String wsKey = Base64.encodeToString(keyBytes, Base64.NO_WRAP);

                StringBuilder req = new StringBuilder();
                req.append("GET ").append(pathAndQuery).append(" HTTP/1.1\r\n");
                req.append("Host: ").append(host).append(":").append(port).append("\r\n");
                req.append("Upgrade: websocket\r\n");
                req.append("Connection: Upgrade\r\n");
                req.append("Sec-WebSocket-Key: ").append(wsKey).append("\r\n");
                req.append("Sec-WebSocket-Version: 13\r\n");
                if (token != null && !token.isEmpty()) {
                    req.append("X-Playback-Token: ").append(token).append("\r\n");
                }
                req.append("\r\n");

                os.write(req.toString().getBytes(StandardCharsets.UTF_8));
                os.flush();

                String headerBlock = readHeaders(in);
                if (headerBlock == null || !headerBlock.contains("101")) {
                    throw new IOException("Handshake rejected: " + (headerBlock == null ? "EOF" : headerBlock.split("\r\n")[0]));
                }

                // Verify Sec-WebSocket-Accept if present
                String expectedAccept = computeAccept(wsKey);
                for (String line : headerBlock.split("\r\n")) {
                    if (line.toLowerCase().startsWith("sec-websocket-accept:")) {
                        String actual = line.substring("sec-websocket-accept:".length()).trim();
                        if (!actual.equals(expectedAccept)) {
                            throw new IOException("Invalid Sec-WebSocket-Accept");
                        }
                    }
                }

                handshakeComplete = true;
                s.setSoTimeout(35_000);
                listener.onOpen();
                readFrameLoop(in);
            } catch (Exception e) {
                if (running) {
                    close("Disconnected: " + e.getMessage());
                }
            }
        }, "PlaybackWS-Read").start();
    }

    public boolean sendText(String text) {
        if (!isConnected() || out == null) return false;
        byte[] payload = text.getBytes(StandardCharsets.UTF_8);
        return sendFrame(0x1, payload);
    }

    public boolean sendPing() {
        if (!isConnected() || out == null) return false;
        return sendFrame(0x9, new byte[0]);
    }

    private boolean sendFrame(int opcode, byte[] payload) {
        OutputStream os = out;
        if (!running || os == null) return false;
        synchronized (writeLock) {
            try {
                ByteArrayOutputStream frame = new ByteArrayOutputStream(payload.length + 14);
                frame.write(0x80 | (opcode & 0x0F));

                int len = payload.length;
                if (len < 126) {
                    frame.write(0x80 | len);
                } else if (len <= 65535) {
                    frame.write(0x80 | 126);
                    frame.write((len >> 8) & 0xFF);
                    frame.write(len & 0xFF);
                } else {
                    frame.write(0x80 | 127);
                    long l = len;
                    for (int shift = 56; shift >= 0; shift -= 8) {
                        frame.write((int) ((l >> shift) & 0xFF));
                    }
                }

                byte[] mask = new byte[4];
                random.nextBytes(mask);
                frame.write(mask);

                byte[] masked = new byte[payload.length];
                for (int i = 0; i < payload.length; i++) {
                    masked[i] = (byte) (payload[i] ^ mask[i % 4]);
                }
                frame.write(masked);

                os.write(frame.toByteArray());
                os.flush();
                return true;
            } catch (IOException e) {
                close("Write failed: " + e.getMessage());
                return false;
            }
        }
    }

    public void close(String reason) {
        boolean wasRunning = running;
        running = false;
        handshakeComplete = false;
        out = null;
        Socket s = socket;
        socket = null;
        if (s != null) {
            try { s.close(); } catch (IOException ignored) {}
        }
        if (wasRunning) {
            listener.onClose(reason == null ? "Closed" : reason);
        }
    }

    private void readFrameLoop(InputStream in) throws IOException {
        while (running) {
            int b0 = in.read();
            if (b0 < 0) break;
            int b1 = in.read();
            if (b1 < 0) break;

            int opcode = b0 & 0x0F;
            boolean masked = (b1 & 0x80) != 0;
            long length = b1 & 0x7F;

            if (length == 126) {
                int hi = in.read();
                int lo = in.read();
                if (hi < 0 || lo < 0) break;
                length = ((hi & 0xFFL) << 8) | (lo & 0xFFL);
            } else if (length == 127) {
                byte[] lenBytes = readExact(in, 8);
                if (lenBytes == null) break;
                length = 0;
                for (byte lb : lenBytes) {
                    length = (length << 8) | (lb & 0xFFL);
                }
            }

            if (length > 2_000_000) {
                throw new IOException("Frame too large");
            }

            byte[] maskKey = masked ? readExact(in, 4) : null;
            if (masked && maskKey == null) break;

            byte[] payload = readExact(in, (int) length);
            if (payload == null) break;

            if (masked) {
                for (int i = 0; i < payload.length; i++) {
                    payload[i] = (byte) (payload[i] ^ maskKey[i % 4]);
                }
            }

            if (opcode == 0x1) {
                listener.onText(new String(payload, StandardCharsets.UTF_8));
            } else if (opcode == 0x8) {
                close("Closed by Mac");
                return;
            } else if (opcode == 0x9) {
                sendFrame(0xA, payload);
            }
        }
        close("Stream ended");
    }

    private static String readHeaders(InputStream in) throws IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        int match = 0;
        while (buf.size() < 8192) {
            int ch = in.read();
            if (ch < 0) return null;
            buf.write(ch);
            if ((match == 0 && ch == '\r')
                || (match == 1 && ch == '\n')
                || (match == 2 && ch == '\r')
                || (match == 3 && ch == '\n')) {
                match++;
                if (match == 4) {
                    return buf.toString(StandardCharsets.UTF_8.name());
                }
            } else {
                match = (ch == '\r') ? 1 : 0;
            }
        }
        return null;
    }

    private static byte[] readExact(InputStream in, int len) throws IOException {
        byte[] data = new byte[len];
        int off = 0;
        while (off < len) {
            int r = in.read(data, off, len - off);
            if (r < 0) return null;
            off += r;
        }
        return data;
    }

    private static String computeAccept(String key) throws Exception {
        MessageDigest sha1 = MessageDigest.getInstance("SHA-1");
        byte[] digest = sha1.digest((key.trim() + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").getBytes(StandardCharsets.US_ASCII));
        return Base64.encodeToString(Arrays.copyOf(digest, digest.length), Base64.NO_WRAP);
    }
}
