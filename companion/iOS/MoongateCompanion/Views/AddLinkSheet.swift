import MoongateRemoteCore
import SwiftUI
import UIKit

/// Sends links to the Mac to download and process. The Mac decides what it
/// takes: the sheet asks it first (`previewAdd`), shows why a link was turned
/// down, and stops at a separate step when anything would cost money. Only
/// the "确认付费并发送" button sends `paidStepsConfirmed: true`.
struct AddLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var text: String
    @State private var parsed = ParsedText()
    @FocusState private var editing: Bool
    @State private var clipboardHasLink = false
    /// The pasteboard's change count at our last paste, so the paste button
    /// stays away until something new is copied.
    @State private var pastedChange: Int?

    @State private var options: AddOptions?
    @State private var optionsFailed = false
    @State private var choice = SubtitleChoice.translated
    @State private var targetLanguage = "zh-Hans"
    @State private var resolution: String?
    /// Choices the person made while the stand-in options were showing;
    /// reading the Mac's later keeps them.
    @State private var touched: Set<Choice> = []
    private enum Choice { case subtitles, language, quality }
    /// The Mac's remembered choice; the phone can switch subtitles any time,
    /// so it does not ask.
    @State private var burnIn = false

    @State private var verdict: Verdict?
    @State private var confirmation: PaidConfirmation?
    @State private var sending: Origin?
    @State private var message: String?
    @State private var detent = PresentationDetent.medium

    init(initialLink: String? = nil) {
        _text = State(initialValue: initialLink ?? "")
    }

    var body: some View {
        NavigationStack {
            form
                .navigationTitle("添加视频")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .cancel) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if sending == .send {
                            ProgressView().accessibilityLabel("正在发送")
                        } else {
                            Button("添加", role: .confirm) { start(.send) }
                                .disabled(!canSend)
                        }
                    }
                }
                .navigationDestination(item: $confirmation) { confirmStep($0) }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(sending != nil)
        .onChange(of: text, initial: true) {
            parsed = Self.parse(text)
            message = nil
        }
        .onChange(of: confirmation) {
            // A long list of paid steps gets the room; a short one fits.
            if let confirmation, confirmation.steps.count > 3 { detent = .large }
        }
        .task {
            await detectClipboard()
            if !clipboardHasLink, text.isEmpty { editing = true }
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from copying a link in another app.
            if phase == .active { Task { await detectClipboard() } }
        }
        // Read again whenever the connection changes, so a failed read
        // mends itself once the Mac is back.
        .task(id: OptionsKey(link: model.link, canAdd: model.can(.add))) { await loadOptions() }
    }

    // MARK: Form

    private var form: some View {
        Form {
            connectionSection
            if clipboardHasLink {
                Section {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in paste(strings) }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            linksSection
            if model.can(.add) {
                optionsSections
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// Why 添加 cannot work now, and the way out; nothing when all is well.
    @ViewBuilder private var connectionSection: some View {
        switch model.link {
        case .connecting:
            Section {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在连接 Mac")
                }
                .foregroundStyle(.secondary)
            }
        case .offline, .unpaired:
            Section {
                HStack(spacing: 12) {
                    Label("Mac 未连接", systemImage: "laptopcomputer.slash")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if model.isRetrying {
                        ProgressView()
                    } else {
                        Button("重试") { model.connect() }
                            .buttonStyle(.borderless)
                    }
                }
            }
        case .online:
            if !model.can(.add) {
                Section { Text(Self.cannotAdd).foregroundStyle(.secondary) }
            }
        }
    }

    private var linksSection: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField("输入视频链接", text: $text, axis: .vertical)
                    .lineLimit(1...5)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($editing)
                if !text.isEmpty {
                    Button("清空", systemImage: "xmark.circle.fill") { text = "" }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.tertiary)
                        .buttonStyle(.borderless)
                }
            }
            let lines = linkLines
            ForEach(lines) { LinkRow(line: $0, compact: lines.count == 1 && $0.problem == nil) }
        } footer: {
            let notes = [message, invalidNote, remainderNote].compactMap { $0 }
            if !notes.isEmpty { Text(notes.joined(separator: "\n")) }
        }
    }

    @ViewBuilder private var optionsSections: some View {
        if let options = shownOptions {
            Section {
                subtitlePicker(options)
                if options.canTranslate, choice == .translated, options.languages.count > 1 {
                    Picker("翻译成", selection: picked($targetLanguage, .language)) {
                        ForEach(options.languages) { Text($0.name).tag($0.code) }
                    }
                }
            } header: {
                Text("字幕")
            } footer: {
                // Only while the defaults stand in for the Mac's settings.
                if optionsFailed {
                    HStack(spacing: 6) {
                        Text("没读到 Mac 上的设置，先用默认的")
                        Button("重试") { Task { await loadOptions() } }
                            .buttonStyle(.borderless)
                            .font(.footnote)
                    }
                }
            }
            if options.resolutions.count > 1 {
                Section {
                    Picker("画质", selection: picked($resolution, .quality)) {
                        ForEach(options.resolutions, id: \.self) {
                            Text(RemoteWording.resolutionName($0)).tag(Optional($0))
                        }
                    }
                }
            }
        } else {
            Section {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("正在读取 Mac 上的选项")
            }
        }
    }

    @ViewBuilder private func subtitlePicker(_ options: AddOptions) -> some View {
        let picker = Picker("字幕", selection: picked($choice, .subtitles)) {
            ForEach(choices(options), id: \.self) { Text(label($0, options)).tag($0) }
        }
        // Three segments stop fitting at the largest text sizes.
        if typeSize.isAccessibilitySize {
            picker.pickerStyle(.inline).labelsHidden()
        } else {
            picker.pickerStyle(.segmented).labelsHidden()
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    /// The title stays in place under the spinner, so the button keeps its size.
    private func busyLabel(_ title: String, busy: Bool, onTint: Bool) -> some View {
        ZStack {
            Text(title).opacity(busy ? 0 : 1)
            if busy {
                ProgressView().tint(onTint ? Color(.systemBackground) : nil)
            }
        }
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: 30)
    }

    // MARK: Paid step

    private func confirmStep(_ paid: PaidConfirmation) -> some View {
        List {
            // Who is paid, written over the steps it does.
            Section {
                ForEach(paid.steps, id: \.self) { step in
                    Label(RemoteWording.paidStep(step), systemImage: Self.symbol(for: step))
                }
            } header: {
                Text(paid.service ?? "付费服务")
            } footer: {
                if paid.request.links.count > 1 {
                    Text("一共 \(paid.request.links.count) 个视频，每个都会用到。")
                }
            }
        }
        // The question is the page's title, so the steps and both answers
        // fit the half-height sheet without scrolling.
        .navigationTitle("这次会用到付费服务")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 10) {
                if let message { footnote(message) }
                Button { start(.confirmPaid) } label: {
                    busyLabel("确认付费并发送", busy: sending == .confirmPaid, onTint: true)
                }
                .primaryButton()
                .frame(maxWidth: Theme.maxButtonWidth)
                Button { start(.videoOnly) } label: {
                    busyLabel(paid.steps.contains(.translation) ? "不翻译，只下载视频" : "只下载视频", busy: sending == .videoOnly, onTint: false)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .frame(maxWidth: Theme.maxButtonWidth)
            }
            .disabled(sending != nil || !model.can(.add))
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 8)
        }
    }

    private static func symbol(for step: AddPreview.PaidStep) -> String {
        switch step {
        case .translation: return "translate"
        case .cloudRecognition: return "waveform"
        case .screenText: return "text.viewfinder"
        case .glosses: return "text.book.closed"
        }
    }

    // MARK: Sending

    private enum Origin { case send, confirmPaid, videoOnly }

    private enum Outcome {
        case sent
        case confirm(PaidConfirmation)
        /// The Mac turned links down; the rows say why.
        case stopped
    }

    private func start(_ origin: Origin) {
        guard sending == nil else { return }
        if origin == .videoOnly { choice = .off }
        sending = origin
        message = nil
        Task {
            defer { sending = nil }
            do {
                let outcome: Outcome
                switch origin {
                case .send, .videoOnly:
                    outcome = try await review()
                case .confirmPaid:
                    guard let paid = confirmation else { return }
                    outcome = try await submit(paid.request, key: paid.key, confirmed: paid.steps, service: paid.service)
                }
                switch outcome {
                case .sent:
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                case let .confirm(paid):
                    confirmation = paid
                case .stopped:
                    confirmation = nil
                }
            } catch is CancellationError {
            } catch {
                message = Self.explain(error)
            }
        }
    }

    /// Asks the Mac what it would do with the links, then sends them, or
    /// stops at the paid step or at links it turned down.
    private func review() async throws -> Outcome {
        let key = request(for: parsed.links)
        let preview: AddPreview
        if let verdict, verdict.key == key {
            // The person saw the turned-down links and now sends the rest.
            preview = verdict.preview
        } else {
            preview = try await model.previewAdd(key)
            verdict = Verdict(key: key, preview: preview)
            if !preview.rejected.isEmpty { return .stopped }
        }
        guard !preview.links.isEmpty else { return .stopped }
        var accepted = key
        accepted.links = preview.links
        guard preview.paidSteps.isEmpty else {
            return .confirm(PaidConfirmation(request: accepted, key: key, steps: preview.paidSteps, service: preview.paidService))
        }
        return try await submit(accepted, key: key, confirmed: nil, service: nil)
    }

    /// `confirmed` is what the person said yes to on the paid step; nil when
    /// nothing was paid.
    private func submit(_ request: AddRequest, key: AddRequest, confirmed: [AddPreview.PaidStep]?, service: String?) async throws -> Outcome {
        var request = request
        request.paidStepsConfirmed = confirmed != nil
        request.confirmedPaidSteps = confirmed ?? []
        request.confirmedPaidService = confirmed == nil ? nil : service
        do {
            let reply = try await model.add(request)
            guard reply.started.isEmpty else { return .sent }
            if reply.rejected.isEmpty { message = "Mac 没有接收这些链接" }
            verdict = Verdict(key: key, preview: AddPreview(links: [], rejected: reply.rejected))
            return .stopped
        } catch let failure as RemoteFailure where failure.code == .needsPaidConfirmation {
            // The Mac's settings changed after the preview (or would now pay
            // for more than was confirmed): show what costs money now and ask.
            let fresh = try await model.previewAdd(request)
            guard !fresh.paidSteps.isEmpty, !fresh.links.isEmpty else { throw failure }
            request.links = fresh.links
            return .confirm(PaidConfirmation(request: request, key: key, steps: fresh.paidSteps, service: fresh.paidService))
        }
    }

    private static let cannotAdd = "Mac 上的月之门还不能从手机添加视频，请更新"

    private static func explain(_ error: Error) -> String {
        if let failure = error as? RemoteFailure, failure.code == .unsupported { return cannotAdd }
        return AppModel.describe(error)
    }

    // MARK: Request

    /// What the form would send now. Screen text and word notes follow the
    /// Mac's remembered choice, and only when translating.
    private func request(for links: [String]) -> AddRequest {
        let defaults = shownOptions?.defaults ?? Self.fallbackOptions.defaults
        let translated = choice == .translated
        return AddRequest(
            links: links,
            output: choice == .off ? .videoOnly : (burnIn ? .burnIn : .subtitleFile),
            targetLanguage: translated ? targetLanguage : nil,
            resolution: resolution,
            screenText: translated && defaults.screenText,
            glosses: translated && defaults.glosses
        )
    }

    private var canSend: Bool {
        guard model.can(.add), sending == nil, !parsed.links.isEmpty else { return false }
        // Wait for the Mac's own choices, unless they could not be read.
        guard shownOptions != nil else { return false }
        if let preview = currentVerdict, preview.links.isEmpty { return false }
        return true
    }

    /// When the Mac turned some links down, 添加 sends the rest; say so.
    private var remainderNote: String? {
        guard let preview = currentVerdict, !preview.rejected.isEmpty, !preview.links.isEmpty else { return nil }
        return "发送其余 \(preview.links.count) 个"
    }

    /// The Mac's answer, while the links and choices are still the ones it
    /// answered for.
    private var currentVerdict: AddPreview? {
        guard let verdict, verdict.key == request(for: parsed.links) else { return nil }
        return verdict.preview
    }

    // MARK: Options

    private var shownOptions: AddOptions? {
        options ?? (optionsFailed ? Self.fallbackOptions : nil)
    }

    /// Used when the Mac's choices cannot be read: Chinese subtitles, the
    /// Mac's own quality. A paid step still needs its own yes.
    private static let fallbackOptions = AddOptions(
        defaults: AddRequest(links: [], output: .subtitleFile, targetLanguage: "zh-Hans"),
        languages: [.init(code: "zh-Hans", name: "简体中文")],
        resolutions: [],
        canTranslate: true,
        translationService: nil
    )

    private func loadOptions() async {
        guard model.can(.add), options == nil else { return }
        let kept = (choice: choice, language: targetLanguage, quality: resolution)
        optionsFailed = false
        do {
            let loaded = try await model.addOptions()
            options = loaded
            apply(loaded)
            // What the person already picked wins over the Mac's defaults,
            // where the Mac offers it.
            if touched.contains(.subtitles), choices(loaded).contains(kept.choice) { choice = kept.choice }
            if touched.contains(.language), loaded.languages.contains(where: { $0.code == kept.language }) {
                targetLanguage = kept.language
            }
            if touched.contains(.quality), let quality = kept.quality, loaded.resolutions.contains(quality) {
                resolution = quality
            }
        } catch is CancellationError {
        } catch {
            optionsFailed = true
        }
    }

    /// A picker binding that remembers the person chose this one.
    private func picked<Value>(_ value: Binding<Value>, _ field: Choice) -> Binding<Value> {
        Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; touched.insert(field) })
    }

    /// Starts from what the Mac remembers from its own add popover.
    private func apply(_ options: AddOptions) {
        let defaults = options.defaults
        let codes = options.languages.map(\.code)
        if let target = defaults.targetLanguage, codes.isEmpty || codes.contains(target) {
            targetLanguage = target
        } else if let first = codes.first {
            targetLanguage = first
        }
        resolution = defaults.resolution ?? options.resolutions.first
        burnIn = defaults.output == .burnIn
        if defaults.output == .videoOnly {
            choice = .off
        } else {
            choice = defaults.targetLanguage != nil && options.canTranslate ? .translated : .original
        }
    }

    private func choices(_ options: AddOptions) -> [SubtitleChoice] {
        options.canTranslate ? [.translated, .original, .off] : [.original, .off]
    }

    private func label(_ choice: SubtitleChoice, _ options: AddOptions) -> String {
        switch choice {
        case .translated:
            // The section header already says 字幕; the short name ("中文",
            // "英语") is the one the player uses.
            return RemoteWording.languageName(targetLanguage)
                ?? options.languages.first { $0.code == targetLanguage }?.name
                ?? "中文"
        case .original: return "原文"
        case .off: return "不要"
        }
    }

    // MARK: Links

    private var linkLines: [LinkLine] {
        let rejected = currentVerdict?.rejected ?? []
        var lines = parsed.links.map { link in
            LinkLine(link: link, problem: rejected.first { LinkLine.same($0.link, link) }?.reason)
        }
        // Turned-down links the Mac wrote differently still get a row.
        for rejection in rejected where !lines.contains(where: { LinkLine.same($0.link, rejection.link) }) {
            lines.append(LinkLine(link: rejection.link, problem: rejection.reason))
        }
        return lines
    }

    private var invalidNote: String? {
        var count = parsed.invalidLines
        // The last line may be a link still being typed.
        if editing, parsed.lastLineInvalid { count -= 1 }
        guard count > 0 else { return nil }
        return parsed.links.isEmpty ? "没有找到视频链接" : "有 \(count) 行不是链接，不会发送"
    }

    private func paste(_ strings: [String]) {
        let pasted = strings.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(reduceMotion ? nil : .default) { clipboardHasLink = false }
        pastedChange = UIPasteboard.general.changeCount
        guard !pasted.isEmpty else { return }
        let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = current.isEmpty ? pasted : current + "\n" + pasted
        editing = false
    }

    private func detectClipboard() async {
        guard UIPasteboard.general.changeCount != pastedChange else {
            withAnimation(reduceMotion ? nil : .default) { clipboardHasLink = false }
            return
        }
        let found = await Self.clipboardHoldsLink()
        // Only the paste button moves; typing never animates the form.
        withAnimation(reduceMotion ? nil : .default) { clipboardHasLink = found }
    }

    /// Checks without reading: neither call shows the paste prompt.
    private static func clipboardHoldsLink() async -> Bool {
        let board = UIPasteboard.general
        guard board.hasStrings else { return false }
        let found = try? await board.detectedPatterns(for: [\.probableWebURL])
        return found?.contains(\UIPasteboard.DetectedValues.probableWebURL) ?? false
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// One link per line, also when a line is a share text like
    /// "【标题】 https://b23.tv/…". Lines without a link are counted.
    private static func parse(_ text: String) -> ParsedText {
        var out = ParsedText()
        var seen = Set<String>()
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for (index, line) in lines.enumerated() {
            let found = links(in: line)
            if found.isEmpty {
                out.invalidLines += 1
                if index == lines.count - 1 { out.lastLineInvalid = true }
            }
            for link in found where seen.insert(link).inserted {
                out.links.append(link)
            }
        }
        return out
    }

    private static func links(in line: String) -> [String] {
        guard let detector else { return [] }
        return detector.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match in
            guard let url = match.url, let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
            return url.absoluteString
        }
    }
}

// MARK: - Pieces

private struct ParsedText: Equatable {
    var links: [String] = []
    /// Lines with no link in them.
    var invalidLines = 0
    var lastLineInvalid = false
}

private enum SubtitleChoice: Hashable {
    /// Translated into the chosen language.
    case translated
    /// The speech's own language, no translation.
    case original
    /// Only the video.
    case off
}

/// What the options read depends on: retried whenever either changes.
private struct OptionsKey: Equatable {
    let link: AppModel.Link
    let canAdd: Bool
}

/// The Mac's answer to a preview, kept with the request it answered.
private struct Verdict {
    let key: AddRequest
    let preview: AddPreview
}

/// The paid step: what the person agrees to, sent exactly as shown.
private struct PaidConfirmation: Identifiable, Hashable {
    let id = UUID()
    let request: AddRequest
    /// The form's request, so a later answer from the Mac lands on its rows.
    let key: AddRequest
    let steps: [AddPreview.PaidStep]
    let service: String?

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct LinkLine: Identifiable {
    let link: String
    let problem: String?
    var id: String { link }

    var site: String {
        guard let host = URL(string: link)?.host?.lowercased() else { return "链接" }
        if host == "youtu.be" || host.hasSuffix("youtube.com") { return "YouTube" }
        if host == "b23.tv" || host.hasSuffix("bilibili.com") { return "Bilibili" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The link without the parts nobody reads.
    var short: String { Self.short(link) }

    static func short(_ link: String) -> String {
        var s = link
        for prefix in ["https://", "http://"] where s.lowercased().hasPrefix(prefix) {
            s.removeFirst(prefix.count)
        }
        if s.lowercased().hasPrefix("www.") { s.removeFirst(4) }
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// The Mac normalises links, so compare without scheme, "www." or a
    /// trailing slash.
    static func same(_ a: String, _ b: String) -> Bool {
        short(a).lowercased() == short(b).lowercased()
    }
}

private struct LinkRow: View {
    let line: LinkLine
    /// One link and nothing wrong: the address is in the field already, so
    /// the row only says it was recognised.
    var compact = false

    var body: some View {
        if compact {
            Label(line.site, systemImage: "link")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            full
        }
    }

    private var full: some View {
        HStack(spacing: 12) {
            Image(systemName: line.problem == nil ? "link" : "exclamationmark.circle")
                .foregroundStyle(line.problem == nil ? Color.secondary : Color.orange)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.site)
                    .font(.subheadline.weight(.medium))
                Text(line.short)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let problem = line.problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
