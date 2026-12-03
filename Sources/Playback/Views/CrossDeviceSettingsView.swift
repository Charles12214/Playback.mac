import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins

/// Simple QR-first Cross-Device setup window for connecting iPhone, Android, or Spotify Connect.
struct CrossDeviceSettingsView: View {
    @ObservedObject var pm: PlaybackManager
    @ObservedObject var spotify: SpotifyConnectService
    @ObservedObject var link: PlaybackLinkServer

    private enum Tab: String, CaseIterable, Identifiable {
        case phone = "Phone (Wi-Fi)"
        case spotify = "Spotify Connect"
        var id: String { rawValue }
    }

    @State private var selectedTab: Tab = .phone
    @State private var showAdvanced: Bool = false
    @State private var copiedBadge: String? = nil

    private let ciContext = CIContext()
    private let qrFilter = CIFilter.qrCodeGenerator()

    init(pm: PlaybackManager) {
        self.pm = pm
        self.spotify = pm.spotifyConnect
        self.link = pm.playbackLink
    }

    var body: some View {
        VStack(spacing: 16) {
            Picker("", selection: $selectedTab) {
                ForEach(Tab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if selectedTab == .phone {
                phoneTab
            } else {
                spotifyTab
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 440, height: 510)
    }

    // MARK: - Phone (QR Code) Tab

    private var phoneTab: some View {
        VStack(spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(statusText)
                        .font(.system(size: 12.5, weight: .semibold))
                }
                Spacer()
                Toggle("Enable", isOn: $link.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))

            if link.isEnabled {
                VStack(spacing: 12) {
                    if let qrImage = generateQRCode(from: link.pairingPageURL) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 176, height: 176)
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white))
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    }

                    Text("Scan with your phone's camera on the same Wi-Fi to connect — works with Apple Music on Android, iPhone, and more.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                }
                .padding(.vertical, 6)

                DisclosureGroup("Advanced & Manual Setup", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("URL:")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(link.primaryEndpointURL)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer()
                            copyButton(id: "endpoint", value: link.primaryEndpointURL)
                        }

                        HStack {
                            Text("Token:")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(link.pairingToken)
                                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
                            Button("New") { link.regenerateToken() }
                                .font(.system(size: 11))
                            Spacer()
                            copyButton(id: "token", value: link.pairingToken)
                        }

                        Toggle("Require pairing token", isOn: $link.requireToken)
                            .font(.system(size: 11))

                        HStack(spacing: 8) {
                            copyButton(id: "pair", label: "Copy Pair Link", value: link.pairingPageURL)
                            copyButton(id: "json", label: "Copy JSON", value: link.sampleJSONBody)
                            Spacer()
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.system(size: 11.5, weight: .medium))
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
            } else {
                Text("Turn on Playback Link to connect your iPhone or Android device over Wi-Fi.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 40)
            }
        }
    }

    private var statusColor: Color {
        if !link.isEnabled { return .secondary }
        if !link.isRunning { return .orange }
        return link.lastConnectedDevice != nil ? .green : Color(red: 0.2, green: 0.78, blue: 0.35)
    }

    private var statusText: String {
        if !link.isEnabled { return "Playback Link paused" }
        if !link.isRunning { return "Starting Wi-Fi bridge…" }
        if let dev = link.lastConnectedDevice, !dev.isEmpty {
            return "Connected: \(dev)"
        }
        return "Ready to pair (Wi-Fi)"
    }

    // MARK: - Spotify Connect Tab

    private var spotifyTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Spotify Connect", systemImage: "dot.radiowaves.left.and.right")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Toggle("", isOn: $spotify.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Text("Syncs lyrics and controls whenever Spotify plays on your phone or speakers.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Circle()
                    .fill(spotify.isConnected ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(
                    spotify.isConnected
                        ? (spotify.activeDeviceName.map { "Connected • \($0)" } ?? "Connected • Waiting for Spotify")
                        : "Not connected"
                )
                .font(.system(size: 12, weight: .medium))
                Spacer()
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Spotify App Client ID")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Paste Client ID from developer.spotify.com", text: $spotify.clientId)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 8) {
                Text("Redirect URI:")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(SpotifyConnectService.redirectURI)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                copyButton(id: "redirect", value: SpotifyConnectService.redirectURI)
            }

            if let err = spotify.lastError {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                if spotify.isConnected {
                    Button("Disconnect") { spotify.disconnect() }
                    Button("Refresh") { Task { await spotify.pollPlaybackOnce() } }
                } else {
                    Button(spotify.isAuthenticating ? "Waiting for Browser…" : "Connect Spotify") {
                        spotify.connect()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(spotify.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || spotify.isAuthenticating)

                    if spotify.isAuthenticating {
                        Button("Cancel") { spotify.cancelAuthentication() }
                    }
                }
            }
            .padding(.top, 4)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    // MARK: - Helpers

    private func generateQRCode(from string: String) -> NSImage? {
        qrFilter.message = Data(string.utf8)
        qrFilter.correctionLevel = "M"
        guard let output = qrFilter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private func copyButton(id: String, label: String = "Copy", value: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copiedBadge = id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if copiedBadge == id { copiedBadge = nil }
            }
        } label: {
            Text(copiedBadge == id ? "Copied" : label)
                .font(.system(size: 11, weight: .medium))
        }
    }
}
