//
//  SpotifyConnectView.swift
//  boringNotch
//
//  Settings rows that connect the heart button to Spotify's Liked Songs.
//

import AppKit
import SwiftUI

struct SpotifyConnectView: View {
    @ObservedObject private var spotify = SpotifyLibrary.shared
    @State private var clientIDText = SpotifyLibrary.shared.clientID
    @State private var copiedRedirect = false

    private var clientIDIsValid: Bool { SpotifyLibrary.isValidClientID(clientIDText) }

    var body: some View {
        HStack {
            Text("Status")
            Spacer()
            statusLabel
        }

        LabeledContent("Client ID") {
            TextField("", text: $clientIDText, prompt: Text(verbatim: "32-character Client ID"))
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: 300)
                .disabled(spotify.isConnected || spotify.status == .connecting)
                .onSubmit(saveClientID)
        }

        LabeledContent("Redirect URI") {
            HStack(spacing: 6) {
                Text(verbatim: SpotifyLibrary.redirectURI)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(SpotifyLibrary.redirectURI, forType: .string)
                    copiedRedirect = true
                } label: {
                    Image(systemName: copiedRedirect ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy redirect URI")
            }
        }

        HStack {
            Link("Open Spotify developer dashboard", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                .font(.callout)
            Spacer()
            if spotify.isConnected {
                Button("Disconnect", role: .destructive) { spotify.disconnect() }
            } else {
                Button(spotify.status == .connecting ? "Connecting…" : "Connect Spotify") {
                    saveClientID()
                    spotify.connect()
                }
                .disabled(!clientIDIsValid || spotify.status == .connecting)
            }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch spotify.status {
        case .connected:
            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .connecting:
            Label("Waiting for sign-in…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .disconnected:
            Text("Not connected").foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .multilineTextAlignment(.trailing)
        }
    }

    private func saveClientID() {
        spotify.setClientID(clientIDText)
        clientIDText = spotify.clientID
    }
}

struct SpotifyConnectFooter: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Lets the heart button show and change your Spotify Liked Songs. Create an app in the Spotify developer dashboard, add the redirect URI above, choose Web API, then paste its Client ID here.")
            Text("Boring Notch asks only to read and change Your Library. It never sees your password, and the sign-in is kept in Boring Notch's own settings. Revoke it any time under Manage apps in your Spotify account.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
