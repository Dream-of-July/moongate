import AppKit
import MoongateCore
import MoongateRemoteHost
import SwiftUI

// MARK: - Home toolbar

/// The home page's iPhone button. Its popover lists the paired phones or
/// pairs one; the connection itself is `RemoteHostController`'s.
struct RemotePhoneButton: View {
    @EnvironmentObject private var remote: RemoteHostController
    @EnvironmentObject private var localizer: Localizer
    @State private var isPresented = false

    var body: some View {
        // It lists the paired phones as often as it pairs one.
        Button(localizer.t(L.Remote.sectionTitle), systemImage: "iphone") { isPresented.toggle() }
            .help(localizer.t(L.Remote.sectionTitle))
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                RemotePhonePanel()
                    .environmentObject(remote)
                    .environmentObject(localizer)
            }
    }
}

/// Paired phones with when each last connected, or the pairing steps and
/// code. Closing it closes the pairing window it opened, as the Settings
/// sheet does; one the Settings sheet opened stays open.
private struct RemotePhonePanel: View {
    @EnvironmentObject private var remote: RemoteHostController
    @EnvironmentObject private var localizer: Localizer
    /// Chosen with "Pair Another", or at once with no phone paired.
    @State private var pairingChosen = false
    @State private var owner = UUID()
    @State private var firewall: FirewallVerdict?

    var body: some View {
        let mode = RemotePhonePanelMode(hasDevices: !remote.devices.isEmpty, pairingChosen: pairingChosen)
        Group {
            switch mode {
            case .devices: devices
            case .pairing: RemotePairingContent(owner: owner)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 300)
        .readsFirewall(into: $firewall)
        .onAppear {
            // Kept on pairing once the phone pairs, so its name is confirmed
            // here instead of the list taking its place.
            guard mode == .pairing else { return }
            pairingChosen = true
            remote.startPairing(owner: owner)
        }
        .onDisappear {
            if remote.invite != nil || remote.isPreparingInvite { remote.cancelPairing(owner: owner) }
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            ForEach(remote.devices) { device in
                Label {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(device.name)
                        Text(RemotePairingContent.lastSeen(device, localizer: localizer))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "iphone")
                }
            }
            if let problem = remote.problem {
                Label(localizer.t(SettingsRemoteSection.problemKey(problem)), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            RemoteFirewallNote(verdict: firewall)
            Button(localizer.t(L.Remote.pairAnother), systemImage: "plus") {
                pairingChosen = true
                remote.startPairing(owner: owner)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Firewall

/// Says so when the Mac's firewall keeps paired phones from connecting
/// directly (they fall back to the slower relay), with the way to change it.
/// Nothing while the firewall lets them in or could not be read.
struct RemoteFirewallNote: View {
    @EnvironmentObject private var localizer: Localizer
    let verdict: FirewallVerdict?

    var body: some View {
        if let verdict, verdict != .open {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Label(localizer.t(L.Remote.firewallBlocks), systemImage: "firewall")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(localizer.t(L.Remote.openFirewall)) {
                    NSWorkspace.shared.open(Firewall.settingsURL)
                }
            }
        }
    }
}

extension View {
    /// Reads the firewall when this appears and again when the app comes
    /// back, as from System Settings. On a view that is always there: the
    /// note itself is often nothing, and nothing never appears.
    func readsFirewall(into verdict: Binding<FirewallVerdict?>) -> some View {
        task { verdict.wrappedValue = await Firewall.check(appPath: Bundle.main.bundlePath) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { verdict.wrappedValue = await Firewall.check(appPath: Bundle.main.bundlePath) }
            }
    }
}

// MARK: - Shared pairing content

/// The steps, the code a phone scans, the time it has left and the way to
/// copy it, or what went wrong. The Settings sheet and the home page's
/// popover show this same view; each closes the pairing window as it goes.
struct RemotePairingContent: View {
    @EnvironmentObject private var remote: RemoteHostController
    @EnvironmentObject private var localizer: Localizer
    /// The view that opens the window; a new code stays its own.
    let owner: UUID

    var body: some View {
        let phase = RemotePairingPhase(remote)
        VStack(spacing: Spacing.xl) {
            if phase.showsSteps { steps }
            main(phase)
                .frame(minHeight: phase.showsSteps ? 260 : 0)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Label {
                Link(localizer.t(L.Remote.stepInstall), destination: RemoteInstallGuide.url(for: localizer.resolved))
            } icon: {
                Image(systemName: "arrow.down.app")
            }
            Label(localizer.t(L.Remote.stepScan), systemImage: "qrcode.viewfinder")
            Label(localizer.t(L.Remote.stepDone), systemImage: "checkmark.circle")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func main(_ phase: RemotePairingPhase) -> some View {
        switch phase {
        case .problem(let problem):
            VStack(spacing: Spacing.lg) {
                Label(localizer.t(SettingsRemoteSection.problemKey(problem)), systemImage: "exclamationmark.triangle")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if phase.canRetry { retry(L.Common.retry) }
            }
        case .paired(let name):
            Label(localizer.t(L.Remote.paired, name), systemImage: "checkmark.circle.fill")
        case .invite(let invite):
            VStack(spacing: Spacing.md) {
                RemotePairingCode(text: invite.url)
                HStack(spacing: Spacing.md) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(localizer.t(
                            L.Remote.expiresIn,
                            RemotePairingPhase.remaining(until: invite.expiresAt, now: context.date)
                        ))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                    Button(localizer.t(L.Remote.copyLink), systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invite.url, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(localizer.t(L.Remote.copyLink))
                }
            }
        case .expired:
            VStack(spacing: Spacing.lg) {
                Text(localizer.t(L.Remote.expired))
                    .foregroundStyle(.secondary)
                retry(L.Remote.tryAgain)
            }
        case .preparing:
            ProgressView()
                .accessibilityLabel(localizer.t(L.Remote.preparing))
        }
    }

    private func retry(_ titleKey: String) -> some View {
        Button(localizer.t(titleKey), systemImage: "arrow.clockwise") { remote.startPairing(owner: owner) }
    }

    static func lastSeen(_ device: RemoteHostController.Device, localizer: Localizer) -> String {
        device.lastSeenAt.map {
            localizer.t(L.Remote.lastSeen, $0.formatted(date: .abbreviated, time: .shortened))
        } ?? localizer.t(L.Remote.neverSeen)
    }
}

/// The QR code a phone scans. Drawn pixel for pixel, black on white in both
/// appearances, so every camera reads it.
struct RemotePairingCode: View {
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
                .accessibilityHidden(true)
        }
    }
}
