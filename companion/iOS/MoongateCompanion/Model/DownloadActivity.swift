import ActivityKit
import MoongateRemoteCore
import UIKit

/// The host sends snapshots over the paired connection. Once iOS suspends
/// it, the widget shows that the last value has gone stale.
@MainActor
final class DownloadActivity {
    private typealias Live = Activity<DownloadAttributes>
    weak var model: AppModel?
    private var artwork = [String:Data]()
    private var fetching = Set<String>()
    private var active: Live?
    private var last: DownloadAttributes.ContentState?
    private var lastSent = Date.distantPast
    private var dismissed = false
    private var update: Task<Void, Never>?

    private var deferred: Task<Void, Never>?

    func sync(_ tasks: [RemoteTask]) {
        // A local development build may omit the separately signed widget.
        guard Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool == true else { return }
        deferred?.cancel()
        deferred = nil
        let running = tasks.filter { $0.state == .running && $0.stage != .done && $0.stage != .cancelled }
        let downloads = running.filter { $0.stage == .downloading }
        if active == nil { active = Live.activities.first }
        let speech = SpeechJobs.shared
        let local = speech.busy && speech.fraction != nil
        let first = downloads.first ?? running.first
        guard ActivityAuthorizationInfo().areActivitiesEnabled, local || first != nil else {
            let old = active
            active = nil
            last = nil
            artwork.removeAll()
            dismissed = false
            update?.cancel()
            if let old { Task { await old.end(nil, dismissalPolicy: .immediate) } }
            return
        }
        if let active, active.activityState == .dismissed || active.activityState == .ended {
            dismissed = true
            self.active = nil
        }
        guard !dismissed else { return }
        typealias Row = DownloadAttributes.Row
        func percent(_ progress: Double?) -> Int? {
            progress.flatMap { $0.isFinite ? Int(min(1,max(0,$0))*100) : nil }
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        var pairs = [(Row,String?)]()
        for task in (downloads + running.filter { $0.stage != .downloading }) {
            let step: String = switch task.stage {
            case .preparing: "准备中"
            case .downloading: "下载中"
            case .recognizing: "转写中"
            case .translating: "翻译字幕"
            case .screenText: "翻译画面"
            case .burning: "压制字幕"
            case .converting: "转换中"
            default: "处理中"
            }
            let safe = task.title.contains("://") || task.title.isEmpty ? "视频" : String(task.title.prefix(40))
            pairs.append((Row(title:safe,step:step,percent:percent(task.progress),device:"laptopcomputer"),task.itemID))
        }
        if local {
            let title = speech.title.contains("://") ? "视频" : String(speech.title.prefix(40))
            let checking = speech.downloading != nil && speech.fraction == 1
            let stage = checking ? "正在校验" : speech.downloading == nil ? "转写中" : "下载模型"
            pairs.insert((Row(title:title,step:stage,
                              percent:checking ? nil : percent(speech.fraction),device:device),speech.itemID),at: min(1,downloads.count))
        }
        let front = Array(pairs.prefix(2))
        let keys = Set(front.compactMap { $0.1 })
        artwork = artwork.filter { keys.contains($0.key) }
        for id in keys where artwork[id] == nil && !fetching.contains(id) {
            guard let model, let item = model.item(id), item.coverRevision != nil else { continue }
            fetching.insert(id)
            Task { [weak self, weak model] in
                let image = await model?.covers.image(for:item,width:640)
                guard let self else { return }
                fetching.remove(id)
                guard let image, let model, model.item(id)?.coverRevision == item.coverRevision else { return }
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let small = UIGraphicsImageRenderer(size:CGSize(width:52,height:30),format:format).image { _ in
                    image.draw(in:CGRect(x:0,y:0,width:52,height:30))
                }
                guard let data = small.jpegData(compressionQuality:0.36) else { return }
                artwork[id] = data
                sync(model.tasks)
            }
        }
        let rows = front.map { pair in
            var row = pair.0
            row.cover = pair.1.flatMap { artwork[$0] }
            return row
        }
        let step = rows[0].step
        var state = DownloadAttributes.ContentState(count:pairs.count,percent:rows[0].percent,step:step,rows:rows)
        // ActivityKit limits the serialized payload. Drop artwork before text.
        for i in rows.indices.reversed() {
            if let encoded = try? JSONEncoder().encode(state), encoded.count < 3800 { break }
            state.rows?[i].cover = nil
        }
        let elapsed = Date().timeIntervalSince(lastSent)
        if active != nil, state == last && elapsed < 15 { return }
        if active != nil, last?.step == step, elapsed < 1 {
            // The host only publishes changes. Keep the trailing snapshot.
            deferred = Task { [weak self] in
                try? await Task.sleep(for: .seconds(min(1, 1 - elapsed)))
                guard !Task.isCancelled else { return }
                self?.sync(tasks)
            }
            return
        }
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(45))
        if let active {
            update?.cancel()
            update = Task { await active.update(content) }
        } else {
            guard UIApplication.shared.applicationState == .active else { return }
            do {
                active = try Live.request(attributes: .init(), content: content)
            } catch {
                dismissed = true
                return
            }
        }
        lastSent = Date()
        last = state
    }
}
