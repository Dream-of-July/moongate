import MoongateRemoteCore
import SwiftUI
import UIKit

/// 分享视频, 存到手机 or 重新处理, picked in a video's "…" menu. Each opens its own sheet.
enum ItemAction: Identifiable, Hashable {
    case share(itemID: String)
    case transcribe(itemID: String)
    case save(itemID: String)
    case reprocess(itemID: String)
    case removeFromMac(itemID: String)

    var id: String {
        switch self {
        case let .transcribe(itemID): return "transcribe-\(itemID)"
        case let .share(itemID): return "share-\(itemID)"
        case let .save(itemID): return "save-\(itemID)"
        case let .reprocess(itemID): return "reprocess-\(itemID)"
        case let .removeFromMac(itemID): return "remove-\(itemID)"
        }
    }
}

/// The two rows in every "…" menu of a video, each only where it works:
/// 存到手机 for a video with a file, 重新处理… where the Mac offers it.
struct ItemActionButtons: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    let start: (ItemAction) -> Void

    /// While this video is being copied, how far it is: the sheet can be
    /// closed and opened again from here.
    private var saveTitle: String {
        guard model.saver.itemID == item.id, let fraction = model.saver.fraction else { return "存至本机" }
        return "存至本机 · \(Int(fraction * 100))%"
    }

    var body: some View {
        let kept = model.downloads.has(item.id)
        let saves = !item.files.isEmpty
        let reprocesses = model.can(.reprocess) && model.isListedOnMac(item) && item.canReprocess == true
        if kept || saves || reprocesses {
            Section {
                if kept {
                    // Kept here: it goes on to Photos, Files or another app
                    // from here, and the sheet removes it.
                    Button("分享视频", systemImage: "square.and.arrow.up") { start(.share(itemID: item.id)) }
                    if model.downloads.canTranscribe(item.id) {
                        Button("转写字幕", systemImage: "waveform") {
                            model.startTranscription(item.id, present: start)
                        }.disabled(SpeechJobs.shared.busy)
                    }
                    Button("已存至本机", systemImage: "checkmark.circle") { start(.save(itemID: item.id)) }
                } else if saves {
                    Button(saveTitle, systemImage: "square.and.arrow.down") { start(.save(itemID: item.id)) }
                        .disabled(!model.isOnline && model.saver.itemID != item.id)
                }
                if reprocesses {
                    Button("重新处理…", systemImage: "arrow.trianglehead.2.clockwise") { start(.reprocess(itemID: item.id)) }
                }
            }
        }
    }
}

extension View {
    /// Presents the sheet for a picked `ItemAction`.
    func itemActionSheet(_ action: Binding<ItemAction?>) -> some View {
        // Removing from the Mac is a question, not a page.
        let page = Binding<ItemAction?> {
            if case .removeFromMac = action.wrappedValue { return nil }
            return action.wrappedValue
        } set: { next in
            if next == nil, case .removeFromMac = action.wrappedValue { return }
            action.wrappedValue = next
        }
        return modifier(RemoveFromMacAlerts(action: action)).sheet(item: page) { action in
            switch action {
            case let .transcribe(itemID): TranscriptionPicker(itemID: itemID)
            case let .share(itemID): VideoShareSheet(itemID: itemID)
            case let .save(itemID): SaveToPhoneSheet(itemID: itemID)
            case let .reprocess(itemID): ReprocessSheet(itemID: itemID)
            case .removeFromMac: EmptyView()
            }
        }
    }
}

/// Last in a video's menu, apart from everything that can be undone here.
struct RemoveFromMacButton: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    let start: (ItemAction) -> Void

    var body: some View {
        if !item.isStream, model.can(.removeItem), model.isListedOnMac(item) {
            Section {
                Button("从 Mac 移除…", systemImage: "trash", role: .destructive) { start(.removeFromMac(itemID: item.id)) }
                    .disabled(!model.isOnline || model.macRemoval.state == .removing)
            }
        }
    }
}

private struct RemoveFromMacAlerts: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var action: ItemAction?
    /// Kept through a lost receipt, when the list may no longer have it.
    @State private var asked: RemoteItem?
    @State private var problem: String?

    private var pending: RemoteItem? {
        guard case let .removeFromMac(itemID) = action else { return nil }
        return model.item(itemID)
    }

    func body(content: Content) -> some View {
        content
            .alert("从 Mac 移除视频？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { action = nil } }),
                   presenting: pending) { item in
                Button("取消", role: .cancel) {}
                Button("移到废纸篓", role: .destructive) { remove(item) }
            } message: { item in
                Text("“\(item.title)”会移到 Mac 的废纸篓。" + (model.downloads.has(item.id) ? "这台 iPhone 上存的视频会保留。" : ""))
            }
            .alert("未能从 Mac 移除", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                if model.macRemoval.canRetry, let asked { Button("重试") { remove(asked) } }
                Button("好", role: .cancel) {}
            } message: { Text(problem ?? "") }
    }

    private func remove(_ item: RemoteItem) {
        asked = item
        Task {
            await model.removeFromMac(item)
            guard model.macRemoval.request?.itemID == item.id else { return }
            switch model.macRemoval.state {
            case .refused(let text), .partialFailure(let text), .unconfirmed(let text): problem = text
            case .completed:
                if !model.downloads.has(item.id) { PlayerPresenter.shared.removedFromMac(item.id) }
            case .idle, .removing: break
            }
        }
    }
}

extension AppModel {
    func startTranscription(_ id: String, present: (ItemAction) -> Void) {
        guard downloads.canTranscribe(id) else { return }
        if SpeechJobs.shared.ready {
            SpeechJobs.shared.transcribe(id, in: downloads)
        } else {
            present(.transcribe(itemID: id))
        }
    }
}

private struct TranscriptionPicker: View {
    @Environment(\.dismiss) private var dismiss
    let itemID: String

    var body: some View {
        NavigationStack {
            SpeechModelPicker(videoID: itemID)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } } }
        }
        .tint(.primary)
    }
}

// MARK: - 重新处理

/// The Mac's 重新处理 sheet on the phone: the same choices, read from the
/// Mac, and nothing else. A pass that may cost money stops at its own page,
/// and only its "确认并重新处理" sends a yes, naming the steps the Mac named.
struct ReprocessSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let itemID: String

    @State private var options: RemoteReprocessOptions?
    /// What the form showed when the Mac's options arrived: 开始处理 waits
    /// for a change.
    @State private var baseline: RemoteReprocessRequest?
    @State private var loadFailure: String?
    @State private var output: AddRequest.Output = .subtitleFile
    @State private var language: String?
    @State private var resolution: String?
    @State private var format: RemoteReprocessRequest.Format = .original
    @State private var style: RemoteReprocessRequest.Style = .bilingual
    @State private var recognition: RemoteReprocessRequest.Recognition = .automatic
    @State private var moreOptions = false
    @State private var confirmation: PaidConfirmation?
    @State private var sending = false
    @State private var message: String?

    struct PaidConfirmation: Hashable {
        let request: RemoteReprocessRequest
        let steps: [AddPreview.PaidStep]
        let service: String?
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("重新处理")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if sending && confirmation == nil {
                            ProgressView().accessibilityLabel("正在开始")
                        } else {
                            Button("开始处理", role: .confirm) { send(nil) }
                                .disabled(!canSend)
                        }
                    }
                }
                .navigationDestination(item: $confirmation) { confirmStep($0) }
        }
        .tint(.primary)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // The system's Liquid Glass sheet: no painted ground over it.
        .interactiveDismissDisabled(sending)
        .task(id: model.isOnline) { await load() }
    }

    @ViewBuilder private var content: some View {
        if let options {
            form(options)
        } else if !model.isOnline {
            ContentUnavailableView(model.offlineTitle, systemImage: "laptopcomputer.slash")
        } else if let loadFailure {
            ContentUnavailableView {
                Label(loadFailure, systemImage: "exclamationmark.triangle")
            } actions: {
                if model.isOnline {
                    Button("重试") { Task { await load(again: true) } }
                        .buttonStyle(ActionCapsuleStyle(kind: .plain, compact: true))
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("正在读取 Mac 上的选项")
        }
    }

    // MARK: Form

    private func form(_ options: RemoteReprocessOptions) -> some View {
        Form {
            Section {
                Picker("字幕", selection: $output) {
                    Text("只要视频").tag(AddRequest.Output.videoOnly)
                    Text("字幕文件").tag(AddRequest.Output.subtitleFile)
                    Text("字幕压进画面").tag(AddRequest.Output.burnIn)
                }
                .pickerStyle(.menu)
                if output != .videoOnly {
                    Picker("翻译成", selection: $language) {
                        ForEach(options.languages, id: \.code) { Text($0.name).tag(Optional($0.code)) }
                        if offersNoTranslation(options) {
                            Text("不翻译").tag(String?.none)
                        }
                    }
                    .pickerStyle(.menu)
                }
            } footer: {
                if let message {
                    Text(message)
                } else {
                    Text("会另存一份新的结果，现有文件不受影响。")
                }
            }
            Section {
                DisclosureGroup("更多选项", isExpanded: $moreOptions) {
                    Picker("画质", selection: $resolution) {
                        if options.keepsCurrentQuality {
                            Text("保持当前画质").tag(String?.none)
                        }
                        ForEach(options.resolutions, id: \.self) { Text(RemoteWording.resolutionName($0)).tag(Optional($0)) }
                    }
                    Picker("输出格式", selection: $format) {
                        ForEach(options.formats, id: \.self) { Text(RemoteWording.formatName($0)).tag($0) }
                    }
                    if output == .burnIn, language != nil {
                        Picker("字幕样式", selection: $style) {
                            ForEach(RemoteReprocessRequest.Style.allCases, id: \.self) { Text(RemoteWording.styleName($0)).tag($0) }
                        }
                    }
                    if output != .videoOnly {
                        Picker("字幕识别", selection: $recognition) {
                            ForEach(RemoteReprocessRequest.Recognition.allCases, id: \.self) {
                                Text(RemoteWording.recognitionName($0)).tag($0)
                            }
                        }
                    }
                }
                .pickerStyle(.menu)
            }
        }
        .scrollContentBackground(.hidden)
        .disabled(sending)
        .onChange(of: output) { _, now in
            // A subtitle file without translation only where the Mac offers it.
            if now == .subtitleFile, language == nil, !options.offersUntranslatedFile {
                language = options.current.targetLanguage ?? options.languages.first?.code
            }
            message = nil
        }
        .onChange(of: request) { message = nil }
    }

    /// 不翻译 burns the speech's own subtitles, or keeps a subtitle file
    /// that already is one (the Mac's rule).
    private func offersNoTranslation(_ options: RemoteReprocessOptions) -> Bool {
        output == .burnIn || options.offersUntranslatedFile
    }

    // MARK: Paid step

    private func confirmStep(_ paid: PaidConfirmation) -> some View {
        List {
            Section {
                ForEach(paid.steps, id: \.self) { step in
                    Label {
                        Text(RemoteWording.paidStep(step))
                    } icon: {
                        Image(systemName: PaidSymbol.of(step))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(paid.service ?? "第三方服务")
            } footer: {
                let who = paid.service.map { "你在 \($0) 的账户" } ?? "你自己的服务账户"
                Text("费用按\(who)计算，月之门本身不收费。")
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("这次可能产生费用")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 10) {
                if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                Button { send(paid) } label: {
                    ZStack {
                        Text("确认并重新处理").opacity(sending ? 0 : 1)
                        if sending { ProgressView() }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(ActionCapsuleStyle(kind: .prominent))
            }
            .frame(maxWidth: Theme.maxButtonWidth)
            .disabled(sending || !model.can(.reprocess))
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 8)
        }
    }

    // MARK: Sending

    /// What the form would send now, without any yes to a payment.
    private var request: RemoteReprocessRequest {
        let current = options?.current
        return RemoteReprocessRequest(
            itemID: itemID,
            output: output,
            // The Mac ignores the language of 只要视频; it is the menu's.
            targetLanguage: output == .videoOnly ? current?.targetLanguage : language,
            resolution: resolution,
            format: format,
            subtitleStyle: style,
            recognition: recognition
        )
    }

    private var canSend: Bool {
        guard options != nil, let baseline, model.can(.reprocess), !sending else { return false }
        return request != baseline
    }

    /// `paid` is the page the person said yes on; nil for the first try.
    private func send(_ paid: PaidConfirmation?) {
        guard !sending else { return }
        let request = paid.map { $0.request.confirming(steps: $0.steps, service: $0.service) } ?? request
        sending = true
        message = nil
        Task {
            defer { sending = false }
            do {
                _ = try await model.reprocess(request)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
            } catch let failure as RemoteFailure where failure.code == .needsPaidConfirmation {
                guard let steps = failure.paidSteps, !steps.isEmpty else {
                    message = AppModel.describe(failure)
                    return
                }
                // Asked again: the Mac would now pay for more or someone else.
                if paid != nil { message = "可能产生费用的步骤或服务变了，请再确认一次" }
                confirmation = PaidConfirmation(request: request.choices, steps: steps, service: failure.paidService)
            } catch is CancellationError {
            } catch {
                message = Self.explain(error)
            }
        }
    }

    private static let cannotReprocess = "请更新 Mac 上的月之门，才能从本机重新处理"

    /// The Mac's own sentence when it says why not; every one it sends is
    /// Chinese and says what to do.
    private static func explain(_ error: Error) -> String {
        if let failure = error as? RemoteFailure {
            switch failure.code {
            case .unsupported: return cannotReprocess
            case .refused, .notFound: return failure.message
            default: break
            }
        }
        return AppModel.describe(error)
    }

    // MARK: Options

    private func load(again: Bool = false) async {
        guard model.isOnline, options == nil || again else { return }
        loadFailure = nil
        do {
            let loaded = try await model.reprocessOptions(itemID: itemID)
            apply(loaded)
        } catch is CancellationError {
        } catch {
            if options == nil { loadFailure = Self.explain(error) }
        }
    }

    private func apply(_ loaded: RemoteReprocessOptions) {
        let current = loaded.current
        output = current.output
        // With 只要视频 it is the language the menu shows once subtitles are picked.
        language = current.targetLanguage
        resolution = current.resolution
        format = current.format ?? .original
        style = current.subtitleStyle ?? .bilingual
        recognition = current.recognition ?? .automatic
        baseline = RemoteReprocessRequest(
            itemID: itemID, output: current.output, targetLanguage: current.targetLanguage,
            resolution: current.resolution, format: format, subtitleStyle: style, recognition: recognition
        )
        options = loaded
    }
}

/// The symbol beside each paid step, as on the add sheet's paid page.
enum PaidSymbol {
    static func of(_ step: AddPreview.PaidStep) -> String {
        switch step {
        case .translation: return "translate"
        case .cloudRecognition: return "waveform"
        case .screenText: return "text.viewfinder"
        case .glosses: return "text.book.closed"
        }
    }
}
