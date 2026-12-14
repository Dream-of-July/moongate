import AppKit
import MoongateRemoteHost
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - iPhone

/// Services & Accounts > iPhone: pair a phone, see the paired ones, remove one.
/// The connection itself is `RemoteHostController`'s; this only drives it.
struct SettingsRemoteSection: View {
    @EnvironmentObject private var remote: RemoteHostController
    @EnvironmentObject private var localizer: Localizer
    @State private var showsPairing = false
    @State private var pendingRemoval: RemoteHostController.Device?

    var body: some View {
        Section {
            ForEach(remote.devices) { device in
                deviceRow(device)
            }
            pairRow
            if let problem = remote.problem, !showsPairing {
                Label(localizer.t(Self.problemKey(problem)), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(localizer.t(L.Remote.sectionTitle))
        } footer: {
            Text(localizer.t(L.Remote.footer))
        }
    }

    private func deviceRow(_ device: RemoteHostController.Device) -> some View {
        LabeledContent {
            Button(localizer.t(L.Remote.remove), role: .destructive) {
                pendingRemoval = device
            }
        } label: {
            Text(device.name)
            Text(device.lastSeenAt.map {
                localizer.t(L.Remote.lastSeen, $0.formatted(date: .abbreviated, time: .shortened))
            } ?? localizer.t(L.Remote.neverSeen))
        }
    }

    private var pairRow: some View {
        Button(localizer.t(L.Remote.pair)) {
            remote.startPairing()
            showsPairing = true
        }
        .sheet(isPresented: $showsPairing) {
            RemotePairingSheet()
                .environmentObject(remote)
                .environmentObject(localizer)
        }
        .confirmationDialog(
            localizer.t(L.Remote.removeTitle, pendingRemoval?.name ?? ""),
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { device in
            Button(localizer.t(L.Remote.remove), role: .destructive) {
                remote.forget(device.id)
            }
            Button(localizer.t(L.Common.cancel), role: .cancel) {}
        } message: { _ in
            Text(localizer.t(L.Remote.removeMessage))
        }
    }

    static func problemKey(_ problem: RemoteHostController.Problem) -> String {
        switch problem {
        case .notReady: L.Remote.problemNotReady
        case .anotherCopy: L.Remote.problemAnotherCopy
        case .keychain: L.Remote.problemKeychain
        case .network: L.Remote.problemNetwork
        }
    }
}

/// The pairing code, the time it has left, and a way out. It closes the
/// pairing window when it goes away, whatever closed it.
private struct RemotePairingSheet: View {
    @EnvironmentObject private var remote: RemoteHostController
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Spacing.xl) {
            Text(localizer.t(L.Remote.pairTitle))
                .font(.headline)
            content
                .frame(minHeight: 280)
            buttons
        }
        .padding(Spacing.xxl)
        .frame(width: 360)
        .onDisappear {
            if remote.invite != nil || remote.isPreparingInvite { remote.cancelPairing() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let problem = remote.problem {
            Label(localizer.t(SettingsRemoteSection.problemKey(problem)), systemImage: "exclamationmark.triangle")
                .multilineTextAlignment(.center)
        } else if let name = remote.justPaired {
            Label(localizer.t(L.Remote.paired, name), systemImage: "checkmark.circle.fill")
        } else if let invite = remote.invite {
            VStack(spacing: Spacing.lg) {
                RemotePairingCode(text: invite.url)
                Text(localizer.t(L.Remote.scanHint))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(localizer.t(L.Remote.expiresIn, Self.remaining(until: invite.expiresAt, now: context.date)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } else if remote.inviteExpired {
            Text(localizer.t(L.Remote.expired))
                .foregroundStyle(.secondary)
        } else {
            ProgressView(localizer.t(L.Remote.preparing))
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            if let invite = remote.invite {
                Button(localizer.t(L.Remote.copyLink)) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(invite.url, forType: .string)
                }
            }
            Spacer()
            if remote.problem != nil || remote.justPaired != nil {
                Button(localizer.t(L.Common.done)) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                if remote.inviteExpired {
                    Button(localizer.t(L.Remote.tryAgain)) { remote.startPairing() }
                        .keyboardShortcut(.defaultAction)
                }
                Button(localizer.t(L.Common.cancel)) {
                    remote.cancelPairing()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    /// "9:41": minutes and seconds left.
    static func remaining(until date: Date, now: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// The QR code a phone scans. Drawn pixel for pixel, black on white in both
/// appearances, so every camera reads it.
private struct RemotePairingCode: View {
    let text: String

    var body: some View {
        if let image = RemoteQRCode.image(for: text) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 200, height: 200)
                .padding(Spacing.md)
                .background(.white, in: .rect(cornerRadius: Radius.card))
        }
    }
}
