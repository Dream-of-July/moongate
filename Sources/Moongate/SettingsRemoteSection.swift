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
    /// The sheet's claim on the pairing window, so the home page's popover
    /// closing does not close it, nor this sheet the popover's.
    @State private var pairingOwner = UUID()
    @State private var firewall: FirewallVerdict?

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
            if !remote.devices.isEmpty {
                RemoteFirewallNote(verdict: firewall)
            }
        } header: {
            Text(localizer.t(L.Remote.sectionTitle))
        } footer: {
            Text(localizer.t(L.Remote.footer))
        }
        .readsFirewall(into: $firewall)
    }

    private func deviceRow(_ device: RemoteHostController.Device) -> some View {
        LabeledContent {
            // 行内按钮只是打开确认框，红色的「破坏性」样式留给确认框里的按钮。
            Button(localizer.t(L.Remote.remove)) {
                pendingRemoval = device
            }
        } label: {
            Text(device.name)
            Text(RemotePairingContent.lastSeen(device, localizer: localizer))
        }
    }

    private var pairRow: some View {
        Button(localizer.t(L.Remote.pair)) {
            remote.startPairing(owner: pairingOwner)
            showsPairing = true
        }
        .sheet(isPresented: $showsPairing) {
            RemotePairingSheet(owner: pairingOwner)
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
        case .removalNotSaved: L.Remote.problemRemovalNotSaved
        case .network: L.Remote.problemNetwork
        }
    }
}

/// The pairing steps and code from `RemotePairingContent`, and a way out.
/// It closes the pairing window when it goes away, whatever closed it.
private struct RemotePairingSheet: View {
    @EnvironmentObject private var remote: RemoteHostController
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.dismiss) private var dismiss
    let owner: UUID

    var body: some View {
        VStack(spacing: Spacing.xl) {
            Text(localizer.t(L.Remote.pairTitle))
                .font(.headline)
            RemotePairingContent(owner: owner)
            buttons
        }
        .padding(Spacing.xxl)
        .frame(width: 360)
        .onDisappear {
            if remote.invite != nil || remote.isPreparingInvite { remote.cancelPairing(owner: owner) }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            Spacer()
            if remote.problem != nil || remote.justPaired != nil {
                Button(localizer.t(L.Common.done)) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(localizer.t(L.Common.cancel)) {
                    remote.cancelPairing(owner: owner)
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }
}
