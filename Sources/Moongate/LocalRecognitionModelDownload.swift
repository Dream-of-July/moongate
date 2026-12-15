import Foundation
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// The one download of recognition files, owned by the app instead of the Settings
/// window: closing Settings lets it finish, reopening Settings shows it again, and only
/// `cancel()` stops it.
@MainActor
final class LocalRecognitionModelDownload: ObservableObject {
    static let shared = LocalRecognitionModelDownload()

    struct Outcome: Equatable {
        let modelID: String
        let installedPath: String
    }

    /// What the download was started for, so its result lands in the right place
    /// whether or not the Settings window is still there.
    struct Request: Equatable {
        /// Where the download was asked for. Setting up recognition for the first time may
        /// change how subtitles are made; picking a model in the model list never does.
        enum Origin: Equatable {
            case capabilitySetup
            case modelList
        }

        var capabilityRequest: LocalRecognitionCapabilitySetupRequest?
        var targetMode: SubtitleRecognitionMode
        var origin: Origin = .capabilitySetup
        /// A model added from a Hugging Face link: what Retry downloads again.
        var addedFromLink: HuggingFaceModelMetadata?
    }

    enum Phase: Equatable {
        case idle
        case downloading(progress: Double?)
        case cancelling
        case failed
        /// Done while Settings was open; Settings applies it and calls `acknowledge()`.
        case finished(Outcome)
    }

    /// Why a download failed, in the three ways the capability sheet can say it.
    enum FailureKind: Equatable {
        case network
        case space
        case other

        static func classify(_ error: Error) -> FailureKind {
            if let installer = error as? ASRModelInstallerError, case .insufficientDiskSpace = installer { return .space }
            if error as? CustomASRModelError == .insufficientSpace { return .space }
            if error as? HuggingFaceLinkError == .network { return .network }
            if error is URLError { return .network }
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return .space }
            if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) { return .space }
            if nsError.domain == NSURLErrorDomain { return .network }
            return .other
        }
    }

    typealias Install = @Sendable (
        _ modelID: String,
        _ progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> ASRModelStatus

    @Published private(set) var phase: Phase = .idle
    /// The model being downloaded, or the one whose download failed (Retry asks for it
    /// again). nil once the download is over.
    @Published private(set) var modelID: String?
    /// Set while `phase` is `.failed`.
    @Published private(set) var failureKind: FailureKind?
    private(set) var request: Request?

    private var task: Task<Void, Never>?
    private var runID = 0
    private var isAttached = false
    private var finishUnattended: ((Outcome, Request) -> Void)?

    var isRunning: Bool {
        switch phase {
        case .downloading, .cancelling: return true
        case .idle, .failed, .finished: return false
        }
    }

    /// Starts the download unless one is running. `finishUnattended` applies the result
    /// when no Settings window is open at the end; it must not capture view state.
    func start(
        modelID: String,
        request: Request,
        install: @escaping Install,
        finishUnattended: @escaping (Outcome, Request) -> Void
    ) {
        guard task == nil else { return }
        runID += 1
        let runID = runID
        self.request = request
        self.finishUnattended = finishUnattended
        self.modelID = modelID
        failureKind = nil
        phase = .downloading(progress: 0)
        task = Task { [weak self] in
            do {
                let status = try await install(modelID) { progress in
                    guard let fraction = progress.fraction else { return }
                    Task { @MainActor in self?.report(fraction, runID: runID) }
                }
                // A status means the file is installed, even if Cancel came during the
                // last check: it is applied, not dropped with the model left on disk unused.
                self?.succeed(
                    Outcome(modelID: modelID, installedPath: status.installedURL.path),
                    runID: runID
                )
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                self?.end(runID: runID, phase: cancelled ? .idle : .failed, failure: FailureKind.classify(error))
            }
        }
    }

    /// The explicit Cancel button. The unfinished file is not kept. Once the bytes are all
    /// there and the installer is checking and moving the file, it is too late: the model
    /// is installed and applied as if Cancel had not been pressed.
    func cancel() {
        guard let task, phase != .cancelling else { return }
        phase = .cancelling
        task.cancel()
    }

    /// A newer request (another task asked for the same files) replaces the old one. The
    /// file being downloaded stays the same, and so does the link it comes from: the list
    /// shows its progress by it, and Retry downloads it again.
    func retarget(_ request: Request) {
        guard isRunning else { return }
        var request = request
        request.addedFromLink = self.request?.addedFromLink
        self.request = request
    }

    /// Settings opened: results are handed to it from now on.
    func attach() {
        isAttached = true
    }

    /// Settings closed: a download still running finishes on its own.
    func detach() {
        isAttached = false
    }

    /// Settings has applied a finished download, or the person moved on from a failure.
    func acknowledge() {
        switch phase {
        case .finished, .failed:
            phase = .idle
            request = nil
            modelID = nil
            failureKind = nil
        case .idle, .downloading, .cancelling:
            break
        }
    }

    private func report(_ fraction: Double, runID: Int) {
        guard runID == self.runID, case .downloading = phase else { return }
        phase = .downloading(progress: fraction)
    }

    private func succeed(_ outcome: Outcome, runID: Int) {
        guard runID == self.runID else { return }
        task = nil
        if isAttached {
            phase = .finished(outcome)
            return
        }
        let request = request
        let apply = finishUnattended
        self.request = nil
        finishUnattended = nil
        modelID = nil
        phase = .idle
        if let request { apply?(outcome, request) }
    }

    private func end(runID: Int, phase: Phase, failure: FailureKind? = nil) {
        guard runID == self.runID else { return }
        task = nil
        finishUnattended = nil
        if phase == .idle {
            request = nil
            modelID = nil
        }
        failureKind = phase == .failed ? (failure ?? .other) : nil
        self.phase = phase
    }
}
