import Foundation
import Observation

/// Asks the paired Mac to make a summary of one video, over the existing
/// `.minutes` exchange. The phone never calls a model: it shows the Mac's
/// offer, sends one yes, and follows the job.
///
/// A yes is sent at most once. When its answer is lost, only free questions
/// (`inspect`, `progress`) find out what became of it.
@MainActor
@Observable
public final class MacSummaryRequest {
    public struct Offer: Equatable, Sendable {
        public let id: UUID
        public let service: String
        public let model: String
        /// Subtitle lines sent, not the number of model calls.
        public let lines: Int
    }

    public enum Problem: Equatable, Sendable {
        case notPaired, unsupported, missing
        /// The last job is gone and left no summary.
        case unfinished
        /// No answer. The job may still be running if a yes was sent.
        case interrupted(mayBeRunning: Bool)
        case mac(SummaryState.Issue)

        public var message: String {
            switch self {
            case .notPaired: "这台 Mac 不再识别本机，请重新配对。"
            case .unsupported: "请更新 Mac 上的月之门。"
            case .missing: "Mac 上找不到这条视频。"
            case .unfinished: "上次的总结没有完成。"
            case .interrupted(mayBeRunning: true): "Mac 可能仍在生成，连上后会继续检查。"
            case .interrupted(mayBeRunning: false): "请检查与 Mac 的连接，然后重试。"
            case .mac(let issue): issue.message
            }
        }
    }

    public enum Phase: Equatable, Sendable {
        case idle, checking, offer(Offer), starting, working, finished, failed(Problem)
    }

    /// What this phone remembers about a yes it sent: kept across pages and
    /// launches, and cleared once the Mac says how it ended.
    public enum Pending: Equatable, Sendable {
        case sent
        case job(UUID)
    }

    public struct Memory {
        let read: @MainActor () -> Pending?
        public let write: @MainActor (Pending?) -> Void
        public init(read: @escaping @MainActor () -> Pending?, write: @escaping @MainActor (Pending?) -> Void) {
            self.read = read
            self.write = write
        }
    }

    /// Throws `CancellationError` when the pairing or the video changed.
    public typealias Send = @MainActor (SummaryAction) async throws -> SummaryState

    public private(set) var phase = Phase.idle
    @ObservationIgnored private var run = 0
    @ObservationIgnored private let pause: @Sendable () async throws -> Void

    public init(pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) }) {
        self.pause = pause
    }

    /// Another Mac, pairing or video: nothing on screen may carry over, and
    /// a late answer is dropped.
    public func reset() {
        run += 1
        phase = .idle
    }

    /// 生成 or 重试. Ends with the Mac's offer, or picks up a job that is
    /// already there; never starts one.
    public func prepare(memory: Memory, send: @escaping Send) async {
        switch phase {
        case .idle, .failed, .finished: break
        case .checking, .offer, .starting, .working: return
        }
        if memory.read() != nil { return await resume(memory: memory, send: send) }
        await attempt(.checking, memory: memory) { [self] run in
            try await follow(try await send(.inspect), run: run, memory: memory, send: send)
        }
    }

    /// The person's yes to the offer on screen. A second tap finds the
    /// offer already taken.
    public func confirm(_ offer: Offer, memory: Memory, send: @escaping Send) async {
        guard phase == .offer(offer) else { return }
        memory.write(.sent)
        await attempt(.starting, memory: memory) { [self] run in
            try await follow(try await send(.generate(offer: offer.id)), run: run, memory: memory, send: send)
        }
    }

    /// Looks for the job of an earlier yes. Replaces a check that was
    /// waiting on a dropped connection.
    public func resume(memory: Memory, send: @escaping Send) async {
        guard let pending = memory.read() else { return }
        await attempt(.checking, memory: memory) { [self] run in
            var state: SummaryState?
            if case .job(let job) = pending {
                state = try await send(.progress(job: job))
                try check(run)
                // Also the answer for a job this Mac no longer remembers.
                if state == .failed(.changed) { state = nil }
            }
            let found: SummaryState
            if let state { found = state } else { found = try await send(.inspect) }
            try check(run)
            if case .offer = found {
                // Nothing is running and nothing was saved. Offering again
                // here, unasked, could read as "it is about to start".
                memory.write(nil)
                phase = .failed(.unfinished)
                return
            }
            try await follow(found, run: run, memory: memory, send: send)
        }
    }

    private func attempt(_ first: Phase, memory: Memory, _ body: @MainActor (Int) async throws -> Void) async {
        run += 1
        let mine = run
        phase = first
        do {
            try await body(mine)
        } catch {
            guard run == mine else { return }
            phase = (error is CancellationError || Task.isCancelled) ? .idle : .failed(problem(error, memory: memory))
        }
    }

    private func check(_ run: Int) throws {
        try Task.checkCancellation()
        guard run == self.run else { throw CancellationError() }
    }

    private func follow(_ first: SummaryState, run: Int, memory: Memory, send: Send) async throws {
        var state = first
        while case .working(let job) = state {
            // Remembered even when this page is already gone.
            memory.write(.job(job))
            try check(run)
            phase = .working
            try await pause()
            try check(run)
            state = try await send(.progress(job: job))
        }
        try check(run)
        memory.write(nil)
        switch state {
        case .ready, .failed(.conflict): phase = .finished
        case .offer(let id, let service, let model, let count):
            phase = .offer(.init(id: id, service: service, model: model, lines: count))
        case .failed(let issue): phase = .failed(.mac(issue))
        case .working: break
        }
    }

    private func problem(_ error: Error, memory: Memory) -> Problem {
        if let failure = error as? RemoteFailure {
            let refusal: Problem? = switch failure.code {
            case .notPaired: .notPaired
            case .unsupported: .unsupported
            case .notFound: .missing
            default: nil
            }
            if let refusal {
                // Refused before any job began: that yes led to nothing.
                if memory.read() == .sent { memory.write(nil) }
                return refusal
            }
        }
        return .interrupted(mayBeRunning: memory.read() != nil)
    }
}

extension SummaryState.Issue {
    public var message: String {
        switch self {
        case .settings: "请在 Mac 设置中检查 AI 服务和密钥。"
        case .subtitles: "Mac 上还没有完整字幕。"
        case .changed: "字幕或服务已更改，请重新确认。"
        case .format: "总结格式有误，请检查 Mac 上的模型。"
        case .image: "Mac 无法截取画面，请检查视频和 FFmpeg。"
        case .failed: "生成失败，请检查 Mac 上的服务和网络。"
        case .conflict: "Mac 已有总结，请重新读取。"
        case .busy: "Mac 正在处理这份总结，请稍后再试。"
        case .tooLarge: "总结过大，请在 Mac 上查看。"
        }
    }
}

extension RemoteSummary {
    /// Older phones filled the overview diagram with "video title → each
    /// chapter". True only for exactly that: every chapter once, in order,
    /// from this title, with no label and no citation. A renamed video or
    /// any other relation keeps the diagram.
    public func onlyRepeatsChapterTitles(videoTitle: String) -> Bool {
        let root = String(videoTitle.prefix(60))
        return chapters.count > 1 && !root.isEmpty && relations.map(\.to) == chapters.map(\.title)
            && relations.allSatisfy { $0.from == root && $0.label.isEmpty && $0.evidence == nil }
    }
}
