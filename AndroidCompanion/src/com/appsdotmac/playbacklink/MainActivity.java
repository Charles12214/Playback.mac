package com.appsdotmac.playbacklink;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.provider.Settings;
import android.service.notification.NotificationListenerService;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.util.List;

/**
 * Simple 2-step companion UI:
 *  1) Scan QR code in Playback.mac once (saves pairing token & Mac identity)
 *  2) Tap "Enable Media Access" once — automatically follows your Mac across Wi-Fi networks.
 */
public final class MainActivity extends Activity implements LinkConfig.StateListener {
    private TextView statusBadge;
    private TextView permissionText;
    private Button permissionButton;
    private TextView nowPlayingText;
    private TextView lastCommandText;
    private LinearLayout discoveredContainer;
    private EditText hostInput;
    private EditText portInput;
    private EditText tokenInput;

    private MacDiscoveryHelper discoveryHelper;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        buildUI();
        handlePairingIntent(getIntent());
        refreshUI();

        discoveryHelper = new MacDiscoveryHelper(this, mac -> {
            new Thread(() -> {
                String token = LinkConfig.getToken(this);
                if (!MacDiscoveryHelper.verifyPlaybackMac(mac.host, mac.port, token)) return;
                runOnUiThread(() -> {
                    if (!LinkConfig.isWsConnected() || LinkConfig.getHost(this).isEmpty()) {
                        LinkConfig.updateHostPort(this, mac.host, mac.port);
                        syncInputsFromPrefs();
                        MediaBridgeService.triggerReconnect();
                    }
                    refreshUI();
                });
            }).start();
        });
        discoveryHelper.start();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handlePairingIntent(intent);
        refreshUI();
    }

    @Override
    protected void onResume() {
        super.onResume();
        LinkConfig.addListener(this);
        syncInputsFromPrefs();
        refreshUI();
        if (hasNotificationAccess()) {
            if (!MediaBridgeService.isServiceConnected()) {
                try {
                    NotificationListenerService.requestRebind(new ComponentName(this, MediaBridgeService.class));
                } catch (Exception ignored) {}
            }
            MediaBridgeService.triggerReconnect();
            if (!LinkConfig.isWsConnected()) {
                triggerAutoFind();
            }
        }
    }

    @Override
    protected void onPause() {
        LinkConfig.removeListener(this);
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        if (discoveryHelper != null) discoveryHelper.stop();
        super.onDestroy();
    }

    @Override
    public void onStateChanged() {
        syncInputsFromPrefs();
        refreshUI();
    }

    private void triggerAutoFind() {
        MediaBridgeService.triggerRediscover();
        if (discoveryHelper != null) {
            discoveryHelper.restart();
            discoveryHelper.findPairedMacAsync(
                LinkConfig.getPort(this),
                LinkConfig.getToken(this),
                LinkConfig.getMdnsHost(this)
            );
        }
    }

    private void handlePairingIntent(Intent intent) {
        if (intent == null) return;
        Uri data = intent.getData();
        if (data == null || !"playbacklink".equals(data.getScheme())) return;
        String host = data.getQueryParameter("host");
        String portStr = data.getQueryParameter("port");
        String token = data.getQueryParameter("token");
        String mdns = data.getQueryParameter("mdns");
        String macName = data.getQueryParameter("name");

        int port = LinkConfig.getPort(this);
        if (portStr != null) {
            try { port = Integer.parseInt(portStr); } catch (NumberFormatException ignored) {}
        }
        LinkConfig.saveMacIdentity(this, mdns, macName);
        if (host != null && !host.isEmpty()) {
            LinkConfig.saveConnection(this, host, port, token == null ? LinkConfig.getToken(this) : token);
            syncInputsFromPrefs();
            MediaBridgeService.triggerReconnect();
        }
    }

    private boolean hasNotificationAccess() {
        String flat = Settings.Secure.getString(getContentResolver(), "enabled_notification_listeners");
        if (flat == null || flat.isEmpty()) return false;
        ComponentName cn = new ComponentName(this, MediaBridgeService.class);
        return flat.contains(cn.flattenToString()) || flat.contains(getPackageName() + "/.MediaBridgeService");
    }

    private void syncInputsFromPrefs() {
        if (hostInput == null) return;
        String curHost = LinkConfig.getHost(this);
        if (!hostInput.hasFocus() && !curHost.equals(hostInput.getText().toString())) {
            hostInput.setText(curHost);
        }
        String curPort = String.valueOf(LinkConfig.getPort(this));
        if (!portInput.hasFocus() && !curPort.equals(portInput.getText().toString())) {
            portInput.setText(curPort);
        }
        String curToken = LinkConfig.getToken(this);
        if (!tokenInput.hasFocus() && !curToken.equals(tokenInput.getText().toString())) {
            tokenInput.setText(curToken);
        }
    }

    private void refreshUI() {
        boolean access = hasNotificationAccess();
        boolean connected = LinkConfig.isWsConnected();

        if (!access) {
            statusBadge.setText("Step 1: Enable Media Access below");
            statusBadge.setTextColor(Color.parseColor("#FFD60A"));
        } else if (connected) {
            statusBadge.setText(LinkConfig.getStatusText());
            statusBadge.setTextColor(Color.parseColor("#30D158"));
        } else if (LinkConfig.getHost(this).isEmpty()) {
            statusBadge.setText("Step 2: Tap Find Mac or scan QR");
            statusBadge.setTextColor(Color.parseColor("#D8B4FE"));
        } else {
            statusBadge.setText(LinkConfig.getStatusText());
            statusBadge.setTextColor(Color.parseColor("#A1A1AA"));
        }

        if (access) {
            permissionText.setText("Media Access granted — Apple Music, Spotify, and YouTube Music sync automatically across Wi-Fi networks.");
            permissionText.setTextColor(Color.parseColor("#30D158"));
            permissionButton.setText("Media Access Settings");
        } else {
            permissionText.setText("Allow Notification Listener access so Playback Link can read song metadata and control playback.");
            permissionText.setTextColor(Color.parseColor("#D4D4D8"));
            permissionButton.setText("Enable Media Access");
        }

        nowPlayingText.setText(LinkConfig.getNowPlayingSummary());
        String cmdInfo = LinkConfig.getLastCommandText();
        if (cmdInfo.isEmpty()) {
            lastCommandText.setVisibility(View.GONE);
        } else {
            lastCommandText.setText(cmdInfo);
            lastCommandText.setVisibility(View.VISIBLE);
        }

        discoveredContainer.removeAllViews();
        List<LinkConfig.DiscoveredMac> macs = LinkConfig.getDiscoveredMacs();
        if (macs.isEmpty()) {
            TextView empty = new TextView(this);
            empty.setText("Searching automatically on your Wi-Fi…");
            empty.setTextColor(Color.parseColor("#8E8E93"));
            empty.setTextSize(13f);
            discoveredContainer.addView(empty);
        } else {
            for (LinkConfig.DiscoveredMac mac : macs) {
                Button btn = makeButton("Use " + mac.name + " (" + mac.host + ":" + mac.port + ")", "#2A2444");
                btn.setOnClickListener(v -> {
                    hostInput.setText(mac.host);
                    portInput.setText(String.valueOf(mac.port));
                    LinkConfig.saveConnection(this, mac.host, mac.port, tokenInput.getText().toString());
                    MediaBridgeService.triggerReconnect();
                });
                discoveredContainer.addView(btn);
            }
        }
    }

    private void buildUI() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(Color.parseColor("#0A0B10"));
        scroll.setFitsSystemWindows(true);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(20), dp(28), dp(20), dp(36));
        scroll.addView(root, new ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        TextView title = new TextView(this);
        title.setText("Playback Link");
        title.setTextColor(Color.WHITE);
        title.setTextSize(26f);
        title.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        root.addView(title);

        TextView subtitle = new TextView(this);
        subtitle.setText("Live lyrics & remote controls on your Mac");
        subtitle.setTextColor(Color.parseColor("#A1A1AA"));
        subtitle.setTextSize(14f);
        subtitle.setPadding(0, dp(2), 0, dp(10));
        root.addView(subtitle);

        statusBadge = new TextView(this);
        statusBadge.setTextSize(13.5f);
        statusBadge.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        statusBadge.setPadding(0, 0, 0, dp(16));
        root.addView(statusBadge);

        LinearLayout permCard = makeCard();
        permCard.addView(makeCardHeading("1. Media Access"));
        permissionText = new TextView(this);
        permissionText.setTextSize(13f);
        permissionText.setPadding(0, dp(6), 0, dp(12));
        permCard.addView(permissionText);
        permissionButton = makeButton("Enable Media Access", "#6C4CE6");
        permissionButton.setOnClickListener(v -> startActivity(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)));
        permCard.addView(permissionButton);
        root.addView(permCard, cardParams());

        LinearLayout nowCard = makeCard();
        nowCard.addView(makeCardHeading("Now Syncing"));
        nowPlayingText = new TextView(this);
        nowPlayingText.setTextColor(Color.WHITE);
        nowPlayingText.setTextSize(14f);
        nowPlayingText.setPadding(0, dp(6), 0, 0);
        nowCard.addView(nowPlayingText);
        lastCommandText = new TextView(this);
        lastCommandText.setTextColor(Color.parseColor("#30D158"));
        lastCommandText.setTextSize(12f);
        lastCommandText.setPadding(0, dp(4), 0, 0);
        lastCommandText.setVisibility(View.GONE);
        nowCard.addView(lastCommandText);
        root.addView(nowCard, cardParams());

        LinearLayout connCard = makeCard();
        connCard.addView(makeCardHeading("2. Your Mac (Auto-Find)"));

        Button autoFindBtn = makeButton("Find Mac Automatically", "#34A853");
        autoFindBtn.setOnClickListener(v -> triggerAutoFind());
        connCard.addView(autoFindBtn);

        discoveredContainer = new LinearLayout(this);
        discoveredContainer.setOrientation(LinearLayout.VERTICAL);
        discoveredContainer.setPadding(0, dp(8), 0, dp(10));
        connCard.addView(discoveredContainer);

        hostInput = makeEditText("Mac IP (auto-updated across networks)", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        portInput = makeEditText("Port (48291)", InputType.TYPE_CLASS_NUMBER);
        tokenInput = makeEditText("Pairing Token (from QR)", InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS);

        connCard.addView(hostInput, inputParams());
        connCard.addView(portInput, inputParams());
        connCard.addView(tokenInput, inputParams());

        Button saveBtn = makeButton("Save & Connect", "#5E5CE6");
        saveBtn.setOnClickListener(v -> {
            String host = hostInput.getText().toString().trim();
            int port = 48291;
            try { port = Integer.parseInt(portInput.getText().toString().trim()); } catch (Exception ignored) {}
            String tok = tokenInput.getText().toString().trim();
            LinkConfig.saveConnection(this, host, port, tok);
            MediaBridgeService.triggerReconnect();
            refreshUI();
        });
        connCard.addView(saveBtn);
        root.addView(connCard, cardParams());

        setContentView(scroll);
    }

    private LinearLayout makeCard() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(16), dp(16), dp(16), dp(16));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(Color.parseColor("#161822"));
        bg.setCornerRadius(dp(16));
        bg.setStroke(dp(1), Color.parseColor("#2A2D3D"));
        card.setBackground(bg);
        return card;
    }

    private TextView makeCardHeading(String text) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextColor(Color.WHITE);
        tv.setTextSize(16f);
        tv.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        return tv;
    }

    private EditText makeEditText(String hint, int inputType) {
        EditText et = new EditText(this);
        et.setHint(hint);
        et.setHintTextColor(Color.parseColor("#71717A"));
        et.setTextColor(Color.WHITE);
        et.setInputType(inputType);
        et.setTextSize(14f);
        et.setPadding(dp(12), dp(10), dp(12), dp(10));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(Color.parseColor("#0D0F16"));
        bg.setCornerRadius(dp(10));
        bg.setStroke(dp(1), Color.parseColor("#27272A"));
        et.setBackground(bg);
        return et;
    }

    private Button makeButton(String title, String hexBg) {
        Button b = new Button(this);
        b.setText(title);
        b.setAllCaps(false);
        b.setTextColor(Color.WHITE);
        b.setTextSize(14f);
        b.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        b.setGravity(Gravity.CENTER);
        b.setPadding(dp(14), dp(11), dp(14), dp(11));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(Color.parseColor(hexBg));
        bg.setCornerRadius(dp(12));
        b.setBackground(bg);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(6);
        b.setLayoutParams(lp);
        return b;
    }

    private LinearLayout.LayoutParams cardParams() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(14);
        return lp;
    }

    private LinearLayout.LayoutParams inputParams() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(8);
        return lp;
    }

    private int dp(int v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }
}
