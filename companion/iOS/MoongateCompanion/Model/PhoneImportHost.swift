import Foundation
import MoongateRemoteCore
import MoongateRemoteKit
import MoongateStream

extension AppModel: PhoneImportHost {
    func copyVideo(_ source: URL, progress: @MainActor @Sendable (PhoneVideoCopy.Progress) -> Void) async throws -> ImportedVideo {
        let kept = try await downloads.importVideo(source, progress: progress)
        // The copy taken from Photos has done its job; a file the person
        // picked elsewhere is never touched.
        if source.deletingLastPathComponent().standardizedFileURL == PickedVideo.folder.standardizedFileURL {
            try? FileManager.default.removeItem(at: PickedVideo.folder)
        }
        return kept
    }

    var uploadPairing: SaveToPhone.PairingGeneration? {
        guard let id = pairing?.hostID, !isPairing else { return nil }
        return savePairingGeneration(for: id)
    }

    var uploadTarget: PhoneUploadTarget {
        guard !isPairing, isOnline, host?.paired == true, let client, client.closeReason == nil,
              let generation = savePairingGeneration(for: client.hostID) else { return .offline }
        return can(.upload) ? .ready(generation) : .unsupported
    }

    func upload(_ video: ImportedVideo, requestID: UUID, approval: PhoneVideoImport.MacApproval?,
                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> UploadReply {
        guard case .ready(let generation) = uploadTarget, let client else { throw PhoneImportError.offline }
        let transfer = Progress(totalUnitCount: 1)
        do {
            let reply = try await client.upload(fileURL: video.url, requestID: requestID, transcribe: true,
                                                paidStepsConfirmed: approval != nil, confirmedPaidSteps: approval?.steps ?? [],
                                                confirmedPaidService: approval?.service) { sent, total in
                if sent == total { transfer.completedUnitCount = 1 }
                progress(sent, total)
            }
            guard savePairingGeneration(for: client.hostID) == generation else { throw PhoneImportError.pairingChanged }
            Task { await refreshLibrary() }
            return reply
        } catch let failure as RemoteFailure {
            throw failure
        } catch let issue as PhoneImportError {
            throw issue
        } catch {
            // A lost receipt may already represent paid work. Retry this UUID
            // instead of starting a second job on the phone.
            if transfer.isFinished { throw PhoneImportError.receipt }
            try Task.checkCancellation()
            if error is CocoaError { throw PhoneImportError.unreadable }
            if case RemoteTransportError.badReply = error { throw PhoneImportError.receipt }
            throw PhoneImportError.offline
        }
    }

    func transcribeLocally(_ id: String, progress: @escaping @MainActor (Double) -> Void) async throws {
        try await SpeechJobs.shared.transcribeImport(id, in: downloads, progress: progress)
    }

    var cloudSpeech: PhoneCloudSpeech? { PhoneKey.speechService() }

    func translationService(_ service: StreamTranslation) -> PhoneImportTranslation? {
        PhoneKey.importTranslation(service)
    }

    func transcript(_ video: ImportedVideo) throws -> RemoteSubtitles? {
        guard video.isCurrent, let saved = downloads.download(video.id), downloads.videoURL(video.id) == video.url,
              saved.file.role == .original, saved.sourceHost == nil else { throw PhoneImportError.changed }
        return saved.subtitles
    }

    func save(_ transcript: RemoteSubtitles, for video: ImportedVideo, replacing previous: RemoteSubtitles?) throws {
        guard try self.transcript(video) == previous else { throw PhoneImportError.changed }
        downloads.refreshSubtitles(transcript, for: video.id, local: true)
        guard try self.transcript(video) == transcript else { throw PhoneImportError.save }
    }
}
