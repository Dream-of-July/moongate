import MoongateStream
import PhoneWhisper
import SwiftUI

struct SpeechModelPicker: View {
    var videoID: String?
    var systemSpeech: SystemSpeechAvailability?
    /// For a file: the system recogniser only hears what plays.
    var whisperOnly = false
    private var forVideo: Bool { videoID != nil }
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage("speechLocale") private var language = "en-US"
    @AppStorage(SpeechJobs.preference) private var engine = ""
    @AppStorage("localSpeech") private var enabled = false
    private var jobs: SpeechJobs { .shared }
    @State private var pendingRemoval: SpeechModel?
    @State private var expanded = false
    @ScaledMetric(relativeTo: .caption) private var boltSize = 11

    var body: some View {
        List {
            if forVideo {
                SpeechLanguagePicker(language: $language)
                    .disabled(jobs.busy)
            } else if !whisperOnly {
                let readiness = systemSpeech?.readiness(for: language) ?? .checking
                let selected = SpeechModel(rawValue: engine) == nil
                Section {
                    Button { chooseEngine("") } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("系统识别", systemImage: "apple.logo")
                                Text(readiness.text).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                        .contentShape(.rect)
                    }
                    .disabled(jobs.busy || readiness == .unavailable)
                    .accessibilityLabel("系统识别")
                    .accessibilityValue(readiness.text)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                } footer: {
                    if let alternative = readiness.systemAlternative {
                        Text("\(alternative)，不会自动切换。")
                    }
                }
            }
            Section {
                ForEach(SpeechModel.allCases.filter {
                    expanded || $0.primary || (!forVideo && $0.rawValue == engine) || jobs.installed.contains($0) || jobs.downloading == $0
                        || jobs.modelError(for: $0) != nil
                }, id: \.self) { model in
                    row(model)
                }
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    HStack {
                        Text(expanded ? "收起" : "更多模型")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.bold())
                    }
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Whisper · Hugging Face")
            }
        }
        .navigationTitle(forVideo ? "选择模型并转写" : "识别模型")
        .navigationBarTitleDisplayMode(.inline)
        .alert("移除模型？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }), presenting: pendingRemoval) { model in
            Button("移除", role: .destructive) {
                jobs.remove(model)
                if !jobs.installed.contains(model), engine == model.rawValue {
                    chooseEngine("")
                    enabled = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("已生成的字幕会保留。")
        }
    }

    private func chooseEngine(_ value: String) {
        jobs.noteSpeechSelectionChange()
        engine = value
    }

    private func row(_ model: SpeechModel) -> some View {
        let installed = jobs.installed.contains(model)
        let selected = model.rawValue == engine
        let englishOnly = model == .english
        let readiness = jobs.readiness(of: model, language: language)
        let unsupported = readiness == .unsupportedLanguage
        let loading = jobs.downloading == model
        let rowDisabled = (jobs.busy && !loading) || unsupported || (loading && !forVideo)
        let issue = jobs.modelError(for: model)
        let size = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
        let spokenName = englishOnly ? "\(model.name)，仅支持英语" : model.name
        let progress = (jobs.fraction ?? 0).formatted(.percent)
        let downloadStatus = installed ? "已下载" : "未下载"
        let voiceStatus = forVideo ? (issue ?? (loading ? progress : downloadStatus))
            : [readiness.text, loading ? progress : nil, issue, unsupported && !loading ? downloadStatus : nil]
                .compactMap { $0 }.joined(separator: "，")
        let spokenStatus = unsupported ? "当前所选语言不是英语，不能选用。\(voiceStatus)" : voiceStatus
        let actionHint = loading ? "正在下载" : forVideo ? (installed ? "开始转写" : "下载后转写")
            : (installed ? "选择模型" : "下载成功后选用")
        return Button {
            guard !loading else { return }
            if installed {
                chooseEngine(model.rawValue)
                if let videoID {
                    jobs.transcribe(videoID, in: app.downloads)
                    dismiss()
                }
            } else if let videoID {
                jobs.install(model, then: videoID, in: app.downloads)
                if jobs.downloading == model { dismiss() }
            } else { jobs.install(model) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(englishOnly ? "Small · Q5（仅英语）" : model.label)
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: englishOnly)
                    HStack(spacing: 9) {
                        HStack(spacing: 1) {
                            ForEach(0..<4, id: \.self) { i in
                                Image(systemName: i < model.speed ? "bolt.fill" : "bolt")
                                    .font(.system(size: boltSize)).opacity(i < model.speed ? 1 : 0.35)
                            }
                        }
                        Label(size, systemImage: "internaldrive").monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if !forVideo { Text(readiness.text).font(.caption).foregroundStyle(.secondary) }
                    if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if loading {
                    Color.clear.frame(width: 26, height: 44)
                } else {
                    Image(systemName: selected ? "checkmark" : installed ? "circle" : "arrow.down.circle")
                        .font(.title3).foregroundStyle(selected ? .primary : .secondary)
                        .frame(width: 26).accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .accessibilityLabel("\(spokenName)，速度 \(model.speed) 级，\(size)")
        .accessibilityValue(spokenStatus)
        .accessibilityHint(actionHint, isEnabled: !rowDisabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
        // An in-progress Settings row is status, not a second action.
        // The separate cancel control stays outside its disabled subtree.
        .disabled(rowDisabled)
        .allowsHitTesting(!loading)
        .overlay(alignment: .trailing) {
            if loading {
                StopTransfer(fraction: jobs.fraction, label: "取消下载", size: 22) { jobs.cancel() }
                    .padding(.trailing, -9)
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .swipeActions {
            if installed, !jobs.busy {
                Button("移除", systemImage: "trash", role: .destructive) { pendingRemoval = model }
            }
        }
    }
}
