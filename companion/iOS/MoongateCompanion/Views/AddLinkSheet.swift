import MoongateRemoteCore
import SwiftUI
import MoongateStream
import UIKit
import UniformTypeIdentifiers

/// Sends links to the Mac to download and process. The Mac decides what it
/// takes: the sheet asks it first (`previewAdd`), shows why a link was turned
/// down, and stops at a separate step when anything would cost money. Only
/// the "确认并添加" button sends `paidStepsConfirmed: true`.
struct AddLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var text = ""
    @State private var saveVideo: Bool?
    @State private var translation: StreamTranslation = {
        guard let name = UserDefaults.standard.string(forKey: "stream.lastService"),
              let service = StreamTranslation(rawValue: name), PhoneKey.saved(service) != nil else { return .local }
        return service
    }()
    @State private var settings = false
    @State private var savedEndpoint: SubtitleEndpoint?
    private var hasKey: Bool { savedEndpoint != nil }
    private static let onThisPhone: [StreamTranslation] = [.original, .automatic, .local, .appleIntelligence]
    private var saving: Bool { saveVideo ?? model.can(.add) }
    @State private var parsed = ParsedText()
    @FocusState private var editing: Bool
    /// The person tapped a link card to change what was pasted: the field
    /// shows until they are done.
    @State private var revising = false
    @State private var clipboardHasLink = false
    /// The pasteboard's change count at our last paste, so the paste button
    /// stays away until something new is copied.
    @State private var pastedChange: Int?
    /// The paste control's height: the shared 44 pt, growing with the text.
    @ScaledMetric(relativeTo: .body) private var pasteHeight: CGFloat = ControlMetrics.height

    @State private var options: AddOptions?
    @State private var optionsFailed = false
    @State private var optionsConnection: UUID?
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

    @State private var draftRevision = UUID()
    @State private var isPresented = true
    @State private var verdict: Verdict?
    @State private var submission: Submission?
    @State private var paidSession: PaidAddSession?
    private var confirmation: PaidConfirmation? { paidSession?.quote }
    private var paidPage: Binding<UUID?> {
        Binding(get: { paidSession?.id }, set: { page in
            if page == nil { discardPaidQuote() }
        })
    }
    private var paidContext: PaidAddSession.Context {
        .init(pairing: model.pairing.map { .init(hostID: $0.hostID, pairedAt: $0.pairedAt) },
              connection: model.addConnection)
    }
    @State private var activeSend: ActiveSend?
    private var sending: Origin? { activeSend?.origin }
    @State private var message: String?
    @State private var importing: URL?
    @State private var detent = PresentationDetent.medium
    private var availableDetents: Set<PresentationDetent> {
        typeSize.isAccessibilitySize ? [.large] : [.medium, .large]
    }
    private var selectedDetent: Binding<PresentationDetent> {
        Binding(
            get: { typeSize.isAccessibilitySize ? .large : detent },
            set: { if !typeSize.isAccessibilitySize { detent = $0 } }
        )
    }

    var body: some View {
        NavigationStack {
            form
                .navigationTitle("添加视频")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) {
                            isPresented = false
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if sending == .send {
                            ProgressView().accessibilityLabel("正在添加")
                        } else {
                            Button("添加", role: .confirm) { start(.send) }
                                .disabled(!canSend)
                        }
                    }
                }
                .navigationDestination(item: paidPage) { page in
                    if let confirmation, paidSession?.id == page { confirmStep(confirmation) }
                }
                .navigationDestination(item: $importing) { url in
                    ImportOptionsPage(url: url) {
                        isPresented = false
                        dismiss()
                    }
                }
        }
        // The cursor, the confirm button and the menus in white, never the
        // system blue.
        .tint(.primary)
        .presentationDetents(availableDetents, selection: selectedDetent)
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $settings, onDismiss: { savedEndpoint = PhoneKey.saved(translation) }) {
            NavigationStack {
                SubtitleServiceEditor(service: translation) { translation = $0 }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { settings = false } }
                    }
            }
        }
        .onChange(of: translation, initial: true) { _, method in savedEndpoint = PhoneKey.saved(method) }
        // The system's Liquid Glass sheet: no painted ground over it.
        .interactiveDismissDisabled(sending != nil)
        .onChange(of: paidContext) { connectionChanged() }
        .onDisappear { isPresented = false }
        .onChange(of: editing) { _, now in
            if !now { revising = false }
        }
        .onChange(of: confirmation) {
            // A long list of paid steps gets the room; a short one fits.
            if let confirmation, confirmation.steps.count > 3 || typeSize.isAccessibilitySize || confirmation.request.links.count > 1 {
                detent = .large
            }
        }
        .task {
            saveVideo = saving
            await detectClipboard()
            if !clipboardHasLink, text.isEmpty { editing = true }
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from copying a link in another app.
            if phase == .active { Task { await detectClipboard() } }
        }
        // Read again whenever the connection changes, so a failed read
        // mends itself once the Mac is back.
        .task(id: paidContext) {
            await loadOptions()
            await recheckPaid()
        }
    }

    // MARK: Form

    private var form: some View {
        Form {
            linksSection
            if text.isEmpty {
                ImportEntrySection { url in
                    editing = false
                    importing = url
                }
            } else {
                // Choices for a link: with none there is nothing to choose.
                linkChoices
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var linkChoices: some View {
        Section {
            if model.can(.add) || saving {
                Toggle("保存视频到 Mac", isOn: Binding(get: { saving }, set: { value in
                    editDraft { saveVideo = value }
                }))
                    .tint(.green)
            }
            if !saving {
                Picker("实时字幕", selection: $translation) {
                    ForEach(Self.onThisPhone, id: \.self) { Text($0.rawValue).tag($0) }
                    Section("API 服务") {
                        ForEach(StreamTranslation.allCases.filter(\.isCloud), id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                if translation.isCloud {
                    Button(hasKey ? "管理翻译服务" : "设置 \(translation.rawValue) 密钥") { settings = true }
                }
            }
        } footer: {
            if !saving {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.can(.add) ? "只保存链接。" : "在线播，下载需连接 Mac。")
                    if translation.isCloud, let savedEndpoint {
                        Text("确认后将分批发送字幕到 \(savedEndpoint.origin)，可能产生费用。每次播放最多 600 次请求。")
                    } else if translation == .automatic {
                        Text("用本机可用的翻译，不会调用 API。网页视频请先开启网站字幕。")
                    } else if translation == .local || translation == .appleIntelligence {
                        Text("在本机翻译为中文。网页视频请先开启网站字幕。")
                    }
                }
            }
        }
        if saving {
            connectionSection
            if model.can(.add) { optionsSection }
        }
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
                    Label(model.offlineTitle, systemImage: "laptopcomputer.slash")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if model.isRetrying {
                        ProgressView()
                    } else if model.canRetry {
                        Button("重试") { model.connect() }
                            .buttonStyle(ActionCapsuleStyle(kind: .plain, compact: true))
                    }
                }
            }
        case .online:
            if !model.can(.add) {
                Section { Text(Self.cannotAdd).foregroundStyle(.secondary) }
            }
        }
    }

    /// The field while typing, or nothing typed yet; once there are links
    /// and the person is not typing, one card per link in its place.
    private var linksSection: some View {
        let lines = linkLines
        let showsField = text.isEmpty || editing || revising || lines.isEmpty
        return Section {
            if showsField {
                field
                // What was recognised, while typing.
                ForEach(lines) { LinkRow(line: $0, compact: lines.count == 1 && $0.problem == nil && $0.note == nil) }
            } else {
                ForEach(lines) { line in
                    LinkCard(line: line, remove: line.inText ? { remove(line) } : nil, edit: revise)
                }
            }
        } footer: {
            let notes = [message, invalidNote, remainderNote].compactMap { $0 }
            if !notes.isEmpty {
                Text(notes.joined(separator: "\n"))
            } else if text.isEmpty {
                // What happens next, once, while there is nothing else to read.
                Text(saving ? "Mac 会下载视频，按你的设置做字幕和翻译。一次可以粘贴多个链接。" : "支持 YouTube 等视频网站和 HTTPS 视频直链。")
            }
        }
    }

    /// Keep the same field/focus when switching layout. At accessibility
    /// sizes the paste button sits below, leaving the full width for the link.
    private var field: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Self.iconGap))
        return layout {
            if !typeSize.isAccessibilitySize {
                Image(systemName: "link")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: Self.iconWidth)
                    .accessibilityHidden(true)
            }
            TextField("粘贴或输入视频链接", text: Binding(get: { text }, set: replaceText), axis: .vertical)
                .lineLimit(1...5)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($editing)
            if !text.isEmpty {
                Button {
                    replaceText("")
                } label: {
                    Label("清空", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: ControlMetrics.height, minHeight: ControlMetrics.height)
                        .contentShape(.rect)
                }
                .foregroundStyle(.tertiary)
                .buttonStyle(.borderless)
            } else if clipboardHasLink {
                PasteControl { strings in paste(strings) }
                    .frame(width: pasteHeight, height: pasteHeight)
                    .accessibilityLabel("粘贴链接")
            }
        }
        .frame(maxWidth: .infinity, minHeight: pasteHeight, alignment: .leading)
    }

    /// The field's symbol column, which the recognised site under it
    /// shares, so the two lines of words start at one edge.
    static let iconWidth: CGFloat = 24
    static let iconGap: CGFloat = 10

    @ViewBuilder private var optionsSection: some View {
        if let options = shownOptions {
            Section {
                subtitleMenu(options)
                if options.resolutions.count > 1 {
                    Picker("画质", selection: picked($resolution, .quality)) {
                        ForEach(options.resolutions, id: \.self) {
                            Text(RemoteWording.resolutionName($0)).tag(Optional($0))
                        }
                    }
                    .pickerStyle(.menu)
                }
            } footer: {
                // Only while the defaults stand in for the Mac's settings.
                if optionsFailed {
                    HStack(spacing: 6) {
                        Text("没读到 Mac 上的设置，先用默认选项")
                        Button("重试") { Task { await loadOptions() } }
                            .buttonStyle(.borderless)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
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

    /// One menu for what the subtitles become: each language the Mac can
    /// translate into, the speech's own language, or none.
    private func subtitleMenu(_ options: AddOptions) -> some View {
        Picker("字幕", selection: subtitlePick(options)) {
            if options.canTranslate {
                Section("翻译成") {
                    ForEach(translationTargets(options), id: \.code) { target in
                        Text(target.name).tag(SubtitlePick.translated(target.code))
                    }
                }
            }
            Section {
                Text(RemoteWording.modeName(.original)).tag(SubtitlePick.original)
                // The sheet's word for "make none", as before: not the
                // player's 关闭, which reads as hiding subtitles that exist.
                Text("无").tag(SubtitlePick.off)
            }
        }
        .pickerStyle(.menu)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    /// The title stays in place under the spinner, so the button keeps its size.
    private func busyLabel(_ title: String, busy: Bool) -> some View {
        ZStack {
            Text(title).opacity(busy ? 0 : 1)
            if busy { ProgressView() }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Paid step

    @ViewBuilder private func paidRow(_ step: AddPreview.PaidStep) -> some View {
        let selected = paidSession?.omitted.contains(step) != true
        let row = HStack(spacing: 10) {
            Label {
                Text(RemoteWording.paidStep(step))
            } icon: {
                Image(systemName: PaidSymbol.of(step)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if !step.isOptionalForAdd {
                Text("必选").font(.footnote).foregroundStyle(.secondary)
            }
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(step.isOptionalForAdd && selected ? .primary : .secondary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .contentShape(.rect)

        if step.isOptionalForAdd {
            Button {
                paidSession?.toggle(step)
                message = nil
            } label: { row }
            .accessibilityValue(selected ? "已选" : "未选")
            .disabled(sending != nil)
        } else {
            row.accessibilityElement(children: .combine)
        }
    }

    private func confirmStep(_ original: PaidConfirmation) -> some View {
        // Navigation keeps its identity while a new quote replaces its contents.
        let paid = confirmation ?? original
        let availability = paidAddAvailability
        let current = confirmation?.id == paid.id
        return List {
            // Who is paid, written over the steps it does.
            Section {
                ForEach(paid.steps, id: \.self) { step in
                    paidRow(step)
                }
            } header: {
                Text(paid.service ?? "第三方服务")
            } footer: {
                // Whose money it is: the person's own account with that
                // service, never a price for the video.
                let who = paid.service.map { "你在 \($0) 的账户" } ?? "你自己的服务账户"
                let each = paid.request.links.count > 1 ? "一共 \(paid.request.links.count) 个视频，每个都会用到。" : ""
                Text("\(each)费用按\(who)计算，月之门本身不收费。")
            }
        }
        .scrollContentBackground(.hidden)
        // The question is the page's title, so the steps and both answers
        // fit the half-height sheet without scrolling.
        .navigationTitle("这次可能产生费用")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaBar(edge: .bottom) {
            // Same size, told apart by style: the white one is the yes.
            VStack(spacing: 10) {
                paidConnectionNotice(availability, for: paid)
                paidReviewNotice
                if let message { footnote(message) }
                Button { performPaidAction(.confirm, draftID: paid.id) } label: {
                    busyLabel("确认并添加", busy: sending == .confirmPaid)
                }
                .buttonStyle(ActionCapsuleStyle(kind: .prominent))
                .disabled(!availability.allows(.confirm, sending: sending != nil, currentDraft: current) || !canUsePaidQuote)
                Button { performPaidAction(.videoOnly, draftID: paid.id) } label: {
                    busyLabel(paid.steps.contains(.translation) ? "不翻译，只下载视频" : "只下载视频", busy: sending == .videoOnly)
                }
                .buttonStyle(ActionCapsuleStyle(kind: .plain))
                .disabled(!availability.allows(.videoOnly, sending: sending != nil, currentDraft: current) || !canUsePaidQuote)
            }
            .frame(maxWidth: Theme.maxButtonWidth)
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 8)
        }
        .onChange(of: availability) { previous, current in
            guard confirmation?.id == paid.id, UIAccessibility.isVoiceOverRunning,
                  let announcement = current.announcement(after: previous) else { return }
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
    }

    private var paidAddAvailability: PaidAddAvailability {
        let link: PaidAddAvailability.Link
        switch model.link {
        case .unpaired: link = .unpaired
        case .connecting: link = .connecting
        case .offline:
            link = .offline(paired: model.pairing != nil, retrying: model.isRetrying,
                            needsPhoneUpdate: !model.canRetry)
        case .online: link = .online(supportsAdd: model.can(.add))
        }
        return PaidAddAvailability(link: link)
    }

    @ViewBuilder private func paidConnectionNotice(_ availability: PaidAddAvailability, for paid: PaidConfirmation) -> some View {
        if let text = availability.message {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("add.paid.connectionStatus")
                if availability.allows(.reconnect, sending: sending != nil, currentDraft: confirmation?.id == paid.id) {
                    Button("重新连接 Mac") { performPaidAction(.reconnect, draftID: paid.id) }
                        .buttonStyle(ActionCapsuleStyle(kind: .plain, compact: true))
                        .accessibilityHint("只连接 Mac，不添加视频")
                        .accessibilityIdentifier("add.paid.reconnect")
                }
            }
        }
    }

    private func performPaidAction(_ action: PaidAddAvailability.Action, draftID: UUID) {
        // State may change between drawing and tapping a button. A past
        // preview's action may not confirm a replacement preview.
        guard paidAddAvailability.allows(action, sending: sending != nil,
                                         currentDraft: confirmation?.id == draftID),
              paidSession?.belongs(to: paidContext.pairing) == true else { return }
        if action != .reconnect, !canUsePaidQuote { return }
        switch action {
        case .reconnect: model.connect()
        case .confirm: start(.confirmPaid)
        case .videoOnly: start(.videoOnly)
        }
    }

    // MARK: Sending

    private var canUsePaidQuote: Bool {
        guard let confirmation, stillCurrent(confirmation.draft) else { return false }
        return paidSession?.canSubmit(in: paidContext) == true
    }

    @ViewBuilder private var paidReviewNotice: some View {
        if paidAddAvailability == .ready, let session = paidSession {
            switch session.phase {
            case .waiting, .checking:
                footnote("正在重新检查费用")
            case let .failed(reason):
                footnote(reason)
                Button("重试") { Task { await recheckPaid() } }
                    .buttonStyle(ActionCapsuleStyle(kind: .plain, compact: true))
            default: EmptyView()
            }
        }
        if paidSession?.interruptedSubmission == true {
            footnote("上次添加结果未确认，请检查 Mac 队列。")
        }
    }

    private func connectionChanged() {
        if let activeSend, activeSend.origin != .send, activeSend.context != paidContext {
            self.activeSend = nil
        }
        guard paidSession?.synchronize(paidContext) == true else {
            clearReceipts()
            return
        }
        submission = nil
        message = nil
    }

    private func recheckPaid() async {
        guard !Task.isCancelled, isPresented, saving, let paid = confirmation,
              draftRevision == paid.draft.revision, request(for: parsed.links) == paid.draft.key,
              paidSession?.synchronize(paidContext) == true,
              let check = paidSession?.beginCheck(in: paidContext) else { return }
        let previous = verdict?.preview
        do {
            let fresh = try await model.previewAdd(check.request, connection: check.connection)
            guard !Task.isCancelled, isPresented, saving, draftRevision == paid.draft.revision,
                  request(for: parsed.links) == paid.draft.key else { return }
            let scoped = check.request.links != paid.draft.key.links
            if scoped { try checkScope(of: fresh, in: check.request.links) }
            guard let result = paidSession?.complete(check, in: paidContext, preview: fresh),
                  result != .ignored else { return }
            let draft = Draft(key: paid.draft.key, revision: paid.draft.revision, connection: check.connection)
            verdict = Verdict(draft: draft, preview: combiningPreview(fresh, previous: scoped ? previous : nil))
            switch result {
            case let .paid(changed):
                message = changed ? "费用范围已变化，请重新确认。" : nil
            case .reviewed:
                if paidSession?.interruptedSubmission == true {
                    message = "上次添加结果未确认，请检查 Mac 队列。"
                } else {
                    message = nil
                }
                discardPaidQuote()
            case .ignored: break
            }
        } catch {
            guard !Task.isCancelled else { return }
            let reason = error is CancellationError ? "未能重新检查费用，请重试。" : Self.explain(error)
            paidSession?.fail(check, in: paidContext, reason: reason)
        }
    }

    private enum Origin { case send, confirmPaid, videoOnly }

    private struct ActiveSend {
        let id = UUID()
        let origin: Origin
        let context: PaidAddSession.Context
    }

    private enum Outcome {
        case received(AddReply, checkedAtPreview: Set<String>)
        case confirm(PaidConfirmation)
        /// The Mac turned links down; the rows say why.
        case stopped
    }

    private func start(_ origin: Origin) {
        guard sending == nil else { return }
        if !saving {
            guard origin == .send, canSend else { return }
            do {
                try model.streams.add(parsed.links, titles: parsed.titles, translation: translation)
                model.openedLibrary = UUID()
                dismiss()
            } catch StreamShelf.Problem.invalid { message = "在线播放需要不含账号密码的 HTTPS 链接" }
            catch { message = "未能保存链接，请检查储存空间" }
            return
        }
        guard let connection = model.addConnection else { return }
        let chosenPaid = confirmation
        let context = paidContext
        let approval: PaidAddSession.Submission?
        if origin == .send {
            guard canSend, chosenPaid == nil else { return }
            approval = nil
        } else {
            guard canUsePaidQuote,
                  let action = paidSession?.beginSubmission(origin == .confirmPaid ? .confirm : .videoOnly, in: context)
            else { return }
            approval = action
        }
        let previousPreview = verdict?.draft == chosenPaid?.draft ? verdict?.preview : nil
        let initialDraft = Draft(key: request(for: parsed.links), revision: draftRevision, connection: connection)
        let send = ActiveSend(origin: origin, context: context)
        activeSend = send
        message = nil
        Task {
            defer {
                if activeSend?.id == send.id { activeSend = nil }
                if let approval { paidSession?.finishSubmission(approval, in: paidContext) }
            }
            do {
                var draft = initialDraft
                guard stillCurrent(draft, approval: approval), paidContext == context else { return }
                let outcome: Outcome
                switch origin {
                case .send:
                    outcome = try await review(draft)
                case .videoOnly:
                    guard let approval else { return }
                    // The alternative belongs to this quote's links, including
                    // no paid approval. Review it before any add.
                    outcome = try await review(draft, scopedTo: approval.request, keeping: previousPreview, approval: approval)
                case .confirmPaid:
                    guard let approval else { return }
                    outcome = try await submit(approval.request, draft: draft, approval: approval)
                }
                guard stillCurrent(draft, approval: approval), paidContext == context else { return }
                if origin == .videoOnly {
                    // Keep the original quote and choices until the alternative
                    // answers on this connection; a disconnect is not success.
                    choice = .off
                    draftRevision = UUID()
                    draft = Draft(key: request(for: parsed.links), revision: draftRevision, connection: connection)
                    if let verdict, verdict.draft == initialDraft {
                        self.verdict = Verdict(draft: draft, preview: verdict.preview)
                    }
                }
                switch outcome {
                case let .received(result, checkedAtPreview):
                    discardPaidQuote()
                    if result.confirmedWholeSubmission(draft.key.links) {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        dismiss()
                    } else {
                        submission = Submission(draft: draft, reply: result, checkedAtPreview: checkedAtPreview)
                    }
                case let .confirm(paid):
                    var paid = paid
                    paid.draft = draft
                    if paidSession != nil {
                        paidSession?.replaceQuote(paid, keepingOmissions: origin == .confirmPaid)
                    } else {
                        paidSession = PaidAddSession(quote: paid, context: context)
                    }
                case .stopped:
                    discardPaidQuote()
                }
            } catch is CancellationError {
            } catch {
                if stillCurrent(initialDraft, approval: approval) { message = Self.explain(error) }
            }
        }
    }

    /// Asks the Mac what it would do with the links, then sends them, or
    /// stops at the paid step or at links it turned down.
    private func review(
        _ draft: Draft, scopedTo alternative: AddRequest? = nil, keeping previous: AddPreview? = nil,
        approval: PaidAddSession.Submission? = nil
    ) async throws -> Outcome {
        let preview: AddPreview
        if alternative == nil, let verdict, verdict.draft == draft {
            // The person saw the turned-down links and now sends the rest.
            preview = verdict.preview
        } else {
            let asking = alternative ?? draft.key
            let fresh = try await model.previewAdd(asking, connection: draft.connection)
            guard stillCurrent(draft, approval: approval) else { return .stopped }
            if alternative != nil { try checkScope(of: fresh, in: asking.links) }
            preview = combiningPreview(fresh, previous: previous)
            verdict = Verdict(draft: draft, preview: preview)
            if !fresh.rejected.isEmpty { return .stopped }
        }
        let fresh = preview.linksNeedingSubmission
        guard !fresh.isEmpty else {
            return preview.queuedLinks.isEmpty ? .stopped : receipt(.init(started: []), keeping: preview)
        }
        var accepted = alternative ?? draft.key
        accepted.links = fresh
        guard preview.paidSteps.isEmpty else {
            return .confirm(PaidConfirmation(request: accepted, draft: draft, steps: preview.paidSteps,
                                             service: preview.paidService, previewRequest: alternative ?? draft.key))
        }
        return try await submit(accepted, draft: draft, approval: approval)
    }

    private func submit(_ request: AddRequest, draft: Draft, approval: PaidAddSession.Submission? = nil) async throws -> Outcome {
        guard stillCurrent(draft, approval: approval) else { return .stopped }
        let preview = verdict?.draft == draft ? verdict?.preview : nil
        do {
            let reply = try await model.add(request, connection: draft.connection)
            let sent = Set(request.links)
            // A malformed receipt cannot turn an unsent duplicate or a
            // rejected link into a fresh success on the phone.
            guard reply.started.allSatisfy(sent.contains),
                  reply.admissions?.allSatisfy({ sent.contains($0.link) }) != false,
                  reply.rejected.allSatisfy({ sent.contains($0.link) }) else {
                return receipt(.init(started: []), keeping: preview)
            }
            return receipt(reply, keeping: preview)
        } catch let failure as RemoteFailure where failure.code == .needsPaidConfirmation {
            // The Mac's settings changed after the preview (or would now pay
            // for more than was confirmed): show what costs money now and ask.
            var request = request
            request.paidStepsConfirmed = false
            request.confirmedPaidSteps = []
            request.confirmedPaidService = nil
            guard stillCurrent(draft, approval: approval) else { return .stopped }
            let fresh = try await model.previewAdd(request, connection: draft.connection)
            guard stillCurrent(draft, approval: approval) else { return .stopped }
            try checkScope(of: fresh, in: request.links)
            let remaining = fresh.linksNeedingSubmission
            if remaining.isEmpty, !fresh.queuedLinks.isEmpty {
                return receipt(.init(started: []), keeping: combiningPreview(fresh, previous: preview))
            }
            guard !fresh.paidSteps.isEmpty, !remaining.isEmpty else { throw failure }
            verdict = Verdict(draft: draft, preview: combiningPreview(fresh, previous: preview))
            let previewRequest = request
            request.links = remaining
            return .confirm(PaidConfirmation(request: request, draft: draft, steps: fresh.paidSteps,
                                             service: fresh.paidService, previewRequest: previewRequest))
        }
    }

    private func checkScope(of preview: AddPreview, in links: [String]) throws {
        let scope = Set(links)
        guard preview.links.allSatisfy(scope.contains),
              preview.rejected.allSatisfy({ scope.contains($0.link) }),
              preview.alreadyQueued?.allSatisfy(scope.contains) != false else {
            throw RemoteFailure(.hostError, "Mac 返回了本次未选择的链接，请重新检查")
        }
    }

    /// Keep checked no-op rows and rejected links that were deliberately not
    /// sent again. A newer exact receipt always takes precedence.
    private func receipt(_ response: AddReply, keeping preview: AddPreview?) -> Outcome {
        guard let preview else { return .received(response, checkedAtPreview: []) }
        var reply = response
        var seen = Set(reply.rejected.map(\.link))
        reply.rejected += preview.rejected.filter { seen.insert($0.link).inserted }
        seen.formUnion(reply.started)
        let queued = preview.queuedLinks
        let existing = preview.links.filter { queued.contains($0) && seen.insert($0).inserted }
        if !existing.isEmpty {
            reply.started += existing
            reply.admissions = (reply.admissions ?? []) + existing.map { .init(link: $0, disposition: .alreadyQueued) }
        }
        return .received(reply, checkedAtPreview: Set(existing))
    }

    private func combiningPreview(_ fresh: AddPreview, previous: AddPreview?) -> AddPreview {
        guard let previous else { return fresh }
        var combined = fresh
        let known = Set(fresh.links).union(fresh.rejected.map(\.link))
        let previouslyQueued = previous.queuedLinks
        let carried = previous.links.filter { !known.contains($0) && previouslyQueued.contains($0) }
        combined.links += carried
        combined.alreadyQueued = (fresh.alreadyQueued ?? []) + carried
        combined.rejected += previous.rejected.filter { !known.contains($0.link) }
        return combined
    }

    private func stillCurrent(_ draft: Draft, approval: PaidAddSession.Submission? = nil) -> Bool {
        guard isPresented && saving && draftRevision == draft.revision
            && model.addConnection == draft.connection && request(for: parsed.links) == draft.key else { return false }
        if let approval { return paidSession?.accepts(approval, in: paidContext) == true }
        return true
    }

    private func replaceText(_ value: String) {
        editDraft {
            text = value
            parsed = Self.parse(value)
        }
    }

    /// Invalidate at the edit itself, not in a later render. A→B→A is an
    /// edit even if the final request has the same links and choices.
    private func editDraft(_ edit: () -> Void) {
        let before = (text, saving, request(for: parsed.links))
        edit()
        guard (text, saving, request(for: parsed.links)) != before else { return }
        draftRevision = UUID()
        clearReceipts()
    }

    private func discardPaidQuote() {
        paidSession?.invalidate()
        paidSession = nil
    }

    private func clearReceipts() {
        verdict = nil
        submission = nil
        discardPaidQuote()
        message = nil
    }

    private static let cannotAdd = "请更新 Mac 上的月之门，才能从本机添加视频"

    private static func explain(_ error: Error) -> String {
        if let failure = error as? RemoteFailure, failure.code == .unsupported { return cannotAdd }
        return AppModel.describe(error)
    }

    // MARK: Request

    /// What the form would send now. Screen text and word notes follow the
    /// Mac's remembered choice, and only when translating.
    private func request(for links: [String]) -> AddRequest {
        let defaults = options?.defaults ?? Self.fallbackOptions.defaults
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
        guard sending == nil, !parsed.links.isEmpty else { return false }
        if !saving { return !translation.isCloud || hasKey }
        guard model.addConnection != nil, currentSubmission == nil else { return false }
        // Wait for the Mac's own choices, unless they could not be read.
        guard shownOptions != nil else { return false }
        if let preview = currentVerdict, preview.linksNeedingSubmission.isEmpty { return false }
        return true
    }

    /// When the Mac turned some links down, 添加 sends the rest; say so.
    private var remainderNote: String? {
        guard currentSubmission == nil, let preview = currentVerdict,
              !preview.rejected.isEmpty, !preview.linksNeedingSubmission.isEmpty else { return nil }
        return "添加其余 \(preview.linksNeedingSubmission.count) 个"
    }

    /// The Mac's answer, while the links and choices are still the ones it
    /// answered for.
    private var currentVerdict: AddPreview? {
        guard let verdict, stillCurrent(verdict.draft) else { return nil }
        return verdict.preview
    }

    private var currentSubmission: Submission? {
        guard let submission, stillCurrent(submission.draft) else { return nil }
        return submission
    }

    // MARK: Options

    private var shownOptions: AddOptions? {
        guard let connection = model.addConnection, optionsConnection == connection else { return nil }
        return options ?? (optionsFailed ? Self.fallbackOptions : nil)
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
        guard let connection = model.addConnection, optionsConnection != connection || options == nil else { return }
        if paidSession?.belongs(to: paidContext.pairing) == true {
            // A reconnect must use the exact draft already shown, including
            // defaults that were implicit in it. The next preview checks costs.
            optionsConnection = connection
            return
        }
        do {
            let loaded = try await model.addOptions(connection: connection)
            guard !Task.isCancelled, model.addConnection == connection else { return }
            let kept = (choice: choice, language: targetLanguage, quality: resolution)
            editDraft {
                optionsConnection = connection
                options = loaded
                optionsFailed = false
                apply(loaded)
                // A person’s choice wins over the Mac’s defaults where offered.
                if touched.contains(.subtitles), choices(loaded).contains(kept.choice) { choice = kept.choice }
                if touched.contains(.language), loaded.languages.contains(where: { $0.code == kept.language }) {
                    targetLanguage = kept.language
                }
                if touched.contains(.quality), let quality = kept.quality, loaded.resolutions.contains(quality) {
                    resolution = quality
                }
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, model.addConnection == connection else { return }
            editDraft {
                optionsConnection = connection
                options = nil
                optionsFailed = true
            }
        }
    }

    /// A picker binding that remembers the person chose this one.
    private func picked<Value>(_ value: Binding<Value>, _ field: Choice) -> Binding<Value> {
        Binding(get: { value.wrappedValue }, set: { picked in
            editDraft {
                value.wrappedValue = picked
                touched.insert(field)
            }
        })
    }

    /// The subtitle menu's one selection, over `choice` and `targetLanguage`.
    private func subtitlePick(_ options: AddOptions) -> Binding<SubtitlePick> {
        Binding(
            get: {
                switch choice {
                case .translated: return .translated(targetLanguage)
                case .original: return .original
                case .off: return .off
                }
            },
            set: { pick in
                editDraft {
                    touched.insert(.subtitles)
                    switch pick {
                    case let .translated(code):
                        choice = .translated
                        targetLanguage = code
                        touched.insert(.language)
                    case .original: choice = .original
                    case .off: choice = .off
                    }
                }
            }
        )
    }

    /// The languages to translate into, by the short name the player uses
    /// ("中文"), or by the Mac's own names where two short names would read
    /// the same (简体 and 繁體 are both "中文").
    private func translationTargets(_ options: AddOptions) -> [(code: String, name: String)] {
        let languages = options.languages.isEmpty
            ? [AddOptions.Language(code: targetLanguage, name: targetLanguage)]
            : options.languages
        let short = languages.map { RemoteWording.languageName($0.code) ?? $0.name }
        let distinct = Set(short).count == short.count
        return zip(languages, short).map { language, name in
            (language.code, distinct ? name : language.name)
        }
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

    // MARK: Links

    private var linkLines: [LinkLine] {
        if let result = currentSubmission {
            let reply = result.reply
            var known = Set(parsed.links)
            let extra = reply.rejected.filter { known.insert($0.link).inserted }.map(\.link)
            return (parsed.links + extra).map { link in
                var line = LinkLine(link: link, problem: nil, title: parsed.titles[link], inText: parsed.links.contains(link))
                switch reply.outcome(for: link) {
                case .admitted(.added): line.note = "已加入 Mac 队列"
                case .admitted(.retried): line.note = "已重新加入 Mac 队列"
                case .admitted(.alreadyQueued):
                    line.note = result.checkedAtPreview.contains(link) ? "检查时已在任务中" : "已在任务中"
                case .admitted(.pendingResolution): line.note = "Mac 已收到，尚未确认新任务"
                case let .rejected(reason): line.problem = reason
                case .unknown: line.note = "Mac 未回报是否新建任务"
                }
                return line
            }
        }
        let preview = currentVerdict
        let rejected = preview?.rejected ?? []
        let queued = preview?.queuedLinks ?? []
        var lines = parsed.links.map { link in
            let problem = rejected.first { $0.link == link }?.reason
                ?? (queued.contains(link) ? nil : rejected.first { LinkLine.same($0.link, link) }?.reason)
            return LinkLine(link: link, problem: problem, note: problem == nil && queued.contains(link) ? "检查时已在任务中" : nil,
                            title: parsed.titles[link], inText: true)
        }
        // Turned-down links the Mac wrote differently still get a row.
        for rejection in rejected where !lines.contains(where: {
            $0.link == rejection.link || (!queued.contains($0.link) && LinkLine.same($0.link, rejection.link))
        }) {
            lines.append(LinkLine(link: rejection.link, problem: rejection.reason, title: nil, inText: false))
        }
        return lines
    }

    private var invalidNote: String? {
        var count = parsed.invalidLines
        // The last line may be a link still being typed.
        if editing, parsed.lastLineInvalid { count -= 1 }
        guard count > 0 else { return nil }
        return parsed.links.isEmpty ? "没有找到视频链接" : "有 \(count) 行不是链接，不会添加"
    }

    private func paste(_ strings: [String]) {
        let pasted = strings.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(reduceMotion ? nil : .default) { clipboardHasLink = false }
        pastedChange = UIPasteboard.general.changeCount
        guard !pasted.isEmpty else { return }
        let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(reduceMotion ? nil : .default) {
            replaceText(current.isEmpty ? pasted : current + "\n" + pasted)
        }
        editing = false
    }

    /// Takes one link out: every line that carries it.
    private func remove(_ line: LinkLine) {
        let kept = text.split(whereSeparator: \.isNewline).filter { row in
            !Self.links(in: String(row)).contains { LinkLine.same($0, line.link) }
        }
        withAnimation(reduceMotion ? nil : .default) {
            replaceText(kept.joined(separator: "\n"))
        }
    }

    /// Back to the text behind the cards, to change it.
    private func revise() {
        revising = true
        // The field is in place on the next pass; focus it then.
        Task { @MainActor in editing = true }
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
            if let first = found.first, out.titles[first] == nil, let title = shareTitle(in: line, before: first) {
                out.titles[first] = title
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

    /// The title a share text carries in 【】 before its link, as Bilibili
    /// writes it ("【标题-哔哩哔哩】 https://b23.tv/…"). Read from the pasted
    /// words only: nothing is fetched.
    private static func shareTitle(in line: String, before link: String) -> String? {
        let head = line.range(of: link).map { String(line[..<$0.lowerBound]) } ?? line
        guard let open = head.firstIndex(of: "【"), let close = head.lastIndex(of: "】"), open < close else { return nil }
        var title = String(head[head.index(after: open)..<close])
        for suffix in ["_哔哩哔哩_bilibili", "_哔哩哔哩", "-哔哩哔哩"] where title.hasSuffix(suffix) {
            title.removeLast(suffix.count)
        }
        title = title.trimmingCharacters(in: .whitespaces)
        return title.isEmpty || title.count > 200 ? nil : title
    }
}

// MARK: - Pieces

private struct ParsedText: Equatable {
    var links: [String] = []
    /// Lines with no link in them.
    var invalidLines = 0
    var lastLineInvalid = false
    /// A title the pasted words gave a link, by link.
    var titles: [String: String] = [:]
}

private enum SubtitleChoice: Hashable {
    /// Translated into the chosen language.
    case translated
    /// The speech's own language, no translation.
    case original
    /// Only the video.
    case off
}

/// One row of the subtitle menu: a language to translate into, or not.
private enum SubtitlePick: Hashable {
    case translated(String)
    case original
    case off
}

/// One version of the form, on one actual Mac connection.
private typealias Draft = PaidAddDraft

/// The Mac's answer to a preview, kept with the request it answered.
private struct Verdict {
    let draft: Draft
    let preview: AddPreview
}

private struct Submission {
    let draft: Draft
    let reply: AddReply
    let checkedAtPreview: Set<String>
}

/// The paid step: what the person agrees to, sent exactly as shown.
private typealias PaidConfirmation = PaidAddQuote

private struct LinkLine: Identifiable {
    let link: String
    var problem: String?
    var note: String? = nil
    /// From the pasted words, when they named the video.
    let title: String?
    /// The link is in the field, so taking it out edits the field.
    let inText: Bool
    var id: String { link }

    private var host: String? { URL(string: link)?.host?.lowercased() }

    var site: String {
        guard let host else { return "链接" }
        if host == "youtu.be" || host.hasSuffix("youtube.com") { return "YouTube" }
        if host == "b23.tv" || host.hasSuffix("bilibili.com") { return "Bilibili" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// A mark per site the Mac knows best; a plain link for the rest.
    var symbol: String {
        switch site {
        case "YouTube": return "play.rectangle.fill"
        case "Bilibili": return "tv.fill"
        default: return "link"
        }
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

/// A recognised link under the field while typing.
private struct LinkRow: View {
    let line: LinkLine
    /// One link and nothing wrong: the address is in the field already, so
    /// the row only says it was recognised.
    var compact = false

    var body: some View {
        if compact {
            // Under the field, in its columns; the site name in the normal
            // text colour, so it reads as found rather than as greyed out.
            HStack(spacing: AddLinkSheet.iconGap) {
                Image(systemName: line.symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: AddLinkSheet.iconWidth)
                    .accessibilityHidden(true)
                Text(line.site)
                    .font(.subheadline)
            }
        } else {
            HStack(spacing: 12) {
                Image(systemName: line.problem == nil ? line.symbol : "exclamationmark.circle")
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
                    } else if let note = line.note {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// A pasted link as a card: the site's mark, the title when the pasted
/// words had one, and the address. Tap to change the text; × takes it out.
private struct LinkCard: View {
    let line: LinkLine
    let remove: (() -> Void)?
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            SiteMark(symbol: line.problem == nil ? line.symbol : "exclamationmark", warning: line.problem != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.title ?? line.site)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text(line.title == nil ? line.short : "\(line.site) · \(line.short)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let problem = line.problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                } else if let note = line.note {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .onTapGesture(perform: edit)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("修改链接")
            .accessibilityAction(.default, edit)
            if let remove {
                Button("移除", systemImage: "xmark.circle.fill", action: remove)
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.borderless)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
                    .padding(.trailing, -10)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A rounded tile with the site's mark, like an app icon's quiet cousin.
private struct SiteMark: View {
    let symbol: String
    var warning = false

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(warning ? AnyShapeStyle(Color.orange.opacity(0.18)) : AnyShapeStyle(.primary.opacity(0.1)))
            .frame(width: 40, height: 40)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(warning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary))
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Paste control

/// The system paste button, full width: the system draws it, so a tap pastes
/// without the "allow paste" prompt. Only the shape and the colours are
/// ours: a white capsule with black words, the app's one prominent style.
private struct PasteControl: UIViewRepresentable {
    let paste: ([String]) -> Void

    func makeUIView(context: Context) -> PasteTarget {
        let target = PasteTarget()
        target.onPaste = paste
        return target
    }

    func updateUIView(_ target: PasteTarget, context: Context) {
        target.onPaste = paste
    }
}

/// Holds the control and takes what it pastes: links or text.
private final class PasteTarget: UIView {
    var onPaste: (([String]) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.url.identifier, UTType.plainText.identifier, UTType.text.identifier,
        ])
        var configuration = UIPasteControl.Configuration()
        // A round icon at the field's end, as quiet as Clear would be; the
        // white capsule it used to be read as a second field above the real one.
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .label
        configuration.baseBackgroundColor = .tertiarySystemFill
        let control = UIPasteControl(configuration: configuration)
        control.target = self
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: leadingAnchor),
            control.trailingAnchor.constraint(equalTo: trailingAnchor),
            control.topAnchor.constraint(equalTo: topAnchor),
            control.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func paste(itemProviders: [NSItemProvider]) {
        Task { @MainActor in
            var strings: [String] = []
            for provider in itemProviders {
                if let text = await Self.text(from: provider) { strings.append(text) }
            }
            onPaste?(strings)
        }
    }

    /// The copied words first: a share text carries the title beside its
    /// link ("【标题】 https://b23.tv/…"). A bare link otherwise.
    private static func text(from provider: NSItemProvider) async -> String? {
        if provider.canLoadObject(ofClass: NSString.self), let text = await load(NSString.self, from: provider) {
            return text as String
        }
        if provider.canLoadObject(ofClass: NSURL.self), let url = await load(NSURL.self, from: provider) {
            return url.absoluteString
        }
        return nil
    }

    private static func load<T: NSItemProviderReading>(_ type: T.Type, from provider: NSItemProvider) async -> T? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: type) { object, _ in
                continuation.resume(returning: object as? T)
            }
        }
    }
}
