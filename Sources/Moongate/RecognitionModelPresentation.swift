import Foundation
#if canImport(MoongateCore)
import MoongateCore
#endif

/// How a recognition model is named and described. Product names ("Tiny", "Large v3")
/// stay as they are in every language; only the descriptions are localized.
struct RecognitionModelPresentation: Equatable {
    let id: String
    /// A product name, or a localization key when `nameIsKey`.
    let name: String
    let nameIsKey: Bool
    let languageKey: String
    /// Said in words only to screen readers: on screen the two ratings below stand for it.
    let noteKey: String
    /// How fast, 1 (slowest) to 4 (fastest): drawn as that many bolts.
    let speed: Int
    /// How accurate, 1 to 4: drawn as that many filled dots.
    let accuracy: Int
    /// Older variants stay out of the list unless they are already installed.
    let listedByDefault: Bool

    func displayName(_ t: (String) -> String) -> String {
        nameIsKey ? t(name) : name
    }

    /// "Multilingual · Balanced".
    func summary(_ t: (String) -> String) -> String {
        "\(t(languageKey)) · \(t(noteKey))"
    }

    /// Built-in models in the order they are listed: smallest first.
    static let builtIn: [RecognitionModelPresentation] = [
        .init(id: "whisper.cpp:tiny-q5_1", name: "Tiny", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteFastest,
              speed: 4, accuracy: 1, listedByDefault: true),
        .init(id: "whisper.cpp:tiny-q8_0", name: "Tiny q8_0", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteFastest,
              speed: 4, accuracy: 1, listedByDefault: false),
        .init(id: "whisper.cpp:base-q5_1", name: "Base", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteVeryFast,
              speed: 4, accuracy: 2, listedByDefault: true),
        .init(id: "whisper.cpp:base-q8_0", name: "Base q8_0", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteVeryFast,
              speed: 4, accuracy: 2, listedByDefault: false),
        .init(id: "whisper.cpp:small-q5_1", name: "Small", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteBalanced,
              speed: 3, accuracy: 2, listedByDefault: true),
        .init(id: "whisper.cpp:small-q8_0", name: "Small q8_0", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteBalanced,
              speed: 3, accuracy: 2, listedByDefault: false),
        // Named apart from the multilingual Small: menus that list models by name alone
        // (the reprocess picker) would show two identical entries.
        .init(id: "whisper.cpp:small.en-q5_1", name: "Small.en", nameIsKey: false,
              languageKey: L.Models.languageEnglish, noteKey: L.Models.noteBalanced,
              speed: 3, accuracy: 2, listedByDefault: false),
        .init(id: "whisper.cpp:medium-q5_0", name: "Medium", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteMoreAccurate,
              speed: 2, accuracy: 3, listedByDefault: true),
        .init(id: "whisper.cpp:large-v3-turbo-q5_0", name: "Large v3 Turbo", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteAccurateFast,
              speed: 3, accuracy: 3, listedByDefault: true),
        .init(id: "whisper.cpp:large-v3-q5_0", name: "Large v3", nameIsKey: false,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteMostAccurate,
              speed: 1, accuracy: 4, listedByDefault: true),
        .init(id: "whisper.cpp:large-v3", name: L.Models.nameLargeV3Full, nameIsKey: true,
              languageKey: L.Models.languageMultilingual, noteKey: L.Models.noteMostAccurateSlowest,
              speed: 1, accuracy: 4, listedByDefault: true),
    ]

    static func builtIn(id: String) -> RecognitionModelPresentation? {
        builtIn.first { $0.id == id }
    }

    /// The name to show for a recorded model id: a built-in name, an added model's own
    /// name, or nil when the id names nothing the person would recognize (the old
    /// "Whisper" placeholder, cloud model names, combined labels).
    static func displayName(
        forModelID id: String?,
        custom: [ASRModelInfo],
        _ t: (String) -> String
    ) -> String? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        if let builtIn = builtIn(id: id) { return builtIn.displayName(t) }
        if let added = custom.first(where: { $0.id == id }) { return added.displayName }
        return nil
    }

    /// Whether this Mac's memory is tight for the model: more than 60% of it.
    static func isMemoryTight(
        requiredMB: Int,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        guard physicalMemoryBytes > 0 else { return false }
        let physicalMB = Double(physicalMemoryBytes) / 1_048_576
        return Double(requiredMB) > physicalMB * 0.6
    }

    /// Added models carry no memory figure: estimated from the file size.
    static func estimatedMemoryMB(fileSizeBytes: Int64) -> Int {
        Int((Double(fileSizeBytes) * 1.3 / 1_048_576).rounded(.up)) + 512
    }

    /// The model this Mac should start with, by its memory. Unchanged from the first
    /// version: the recommendation waits for an evaluation of the larger models.
    static func recommendedModelID(physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> String {
        let memoryGB = physicalMemoryBytes / (1024 * 1024 * 1024)
        if memoryGB >= 32 { return "whisper.cpp:large-v3-turbo-q5_0" }
        if memoryGB >= 8 { return "whisper.cpp:small-q5_1" }
        if memoryGB >= 4 { return "whisper.cpp:base-q5_1" }
        return "whisper.cpp:tiny-q5_1"
    }
}

/// One line of the model list on the Recognition page.
struct RecognitionModelRow: Identifiable, Equatable {
    let entry: ASRModelCatalogEntry
    let name: String
    /// "Multilingual · Balanced · 190 MB"; on a Mac with little memory for the model the
    /// middle part says so instead. On screen a built-in model shows it as marks (a globe,
    /// bolts, dots); this sentence is what screen readers say.
    let summary: String
    let isRecommended: Bool
    let isMemoryTight: Bool
    let isCustom: Bool
    /// Built-in models only: 1–4 bolts and 1–4 dots. Nil for an added model, which
    /// says where it came from in words.
    var speed: Int? = nil
    var accuracy: Int? = nil
    /// Only English, not every language: marked "EN" instead of a globe.
    var isEnglishOnly = false
    /// "190 MB".
    var sizeText = ""

    var id: String { entry.id }

    /// The built-in models to list: the current set, plus older variants already installed.
    static func builtInRows(
        entries: [ASRModelCatalogEntry],
        recommendedID: String,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        t: (String) -> String,
        formatSize: (Int64) -> String
    ) -> [RecognitionModelRow] {
        RecognitionModelPresentation.builtIn.compactMap { presentation in
            guard let entry = entries.first(where: { $0.id == presentation.id }),
                  presentation.listedByDefault || entry.isInstalled else { return nil }
            let tight = RecognitionModelPresentation.isMemoryTight(
                requiredMB: entry.memoryRequiredMB, physicalMemoryBytes: physicalMemoryBytes
            )
            let note = tight ? t(L.Models.lowMemory) : t(presentation.noteKey)
            return RecognitionModelRow(
                entry: entry,
                name: presentation.displayName(t),
                summary: "\(t(presentation.languageKey)) · \(note) · \(formatSize(entry.sizeBytes))",
                isRecommended: entry.id == recommendedID && !tight,
                isMemoryTight: tight,
                isCustom: false,
                speed: presentation.speed,
                accuracy: presentation.accuracy,
                isEnglishOnly: presentation.languageKey == L.Models.languageEnglish,
                sizeText: formatSize(entry.sizeBytes)
            )
        }
    }

    /// Models the person added, in the order they were added.
    static func customRows(
        entries: [ASRModelCatalogEntry],
        custom: [ASRModelInfo],
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        t: (String) -> String,
        formatSize: (Int64) -> String
    ) -> [RecognitionModelRow] {
        custom.compactMap { model in
            guard let entry = entries.first(where: { $0.id == model.id }) else { return nil }
            let tight = RecognitionModelPresentation.isMemoryTight(
                requiredMB: RecognitionModelPresentation.estimatedMemoryMB(fileSizeBytes: model.sizeBytes),
                physicalMemoryBytes: physicalMemoryBytes
            )
            let source = model.sourceDescription == CustomASRModelSource.huggingFace.rawValue
                ? t(L.Models.noteCustomLink)
                : t(L.Models.noteCustomFile)
            let note = tight ? t(L.Models.lowMemory) : source
            return RecognitionModelRow(
                entry: entry,
                name: model.displayName,
                summary: "\(note) · \(formatSize(model.sizeBytes))",
                isRecommended: false,
                isMemoryTight: tight,
                isCustom: true,
                sizeText: formatSize(model.sizeBytes)
            )
        }
    }
}

/// What changes in the settings when a model is downloaded or deleted.
enum RecognitionModelChoice {
    /// A download started from the model list finished. It becomes the model in use,
    /// unless subtitles come only from the video sites: that choice is left alone, and so
    /// is how subtitles are made.
    static func settings(_ settings: AppSettings, afterModelListDownload outcome: LocalRecognitionModelDownload.Outcome) -> AppSettings {
        guard settings.subtitleRecognitionMode != .platformOnly else { return settings }
        var updated = settings
        updated.localASRModelID = outcome.modelID
        updated.localASRModelPath = outcome.installedPath
        updated.localASREnabled = true
        return updated
    }

    /// The model to switch to when the one in use is deleted: the recommended one if it
    /// is installed, else the largest that fits this Mac's memory, else the smallest left.
    static func replacement(
        afterDeleting id: String,
        installed: [ASRModelCatalogEntry],
        custom: [ASRModelInfo] = [],
        recommendedID: String,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> ASRModelCatalogEntry? {
        let remaining = installed.filter { $0.isInstalled && $0.id != id }
        if let recommended = remaining.first(where: { $0.id == recommendedID }) { return recommended }
        func requiredMB(_ entry: ASRModelCatalogEntry) -> Int {
            custom.contains { $0.id == entry.id }
                ? RecognitionModelPresentation.estimatedMemoryMB(fileSizeBytes: entry.sizeBytes)
                : entry.memoryRequiredMB
        }
        let fitting = remaining.filter {
            !RecognitionModelPresentation.isMemoryTight(requiredMB: requiredMB($0), physicalMemoryBytes: physicalMemoryBytes)
        }
        if let largest = fitting.max(by: { $0.sizeBytes < $1.sizeBytes }) { return largest }
        return remaining.min(by: { $0.sizeBytes < $1.sizeBytes })
    }

    /// The settings after deleting a model: nothing changes unless it was the one in use.
    /// Then the replacement takes over; with none left, recognition on this Mac is off.
    static func settings(
        _ settings: AppSettings,
        afterDeleting id: String,
        replacement: ASRModelCatalogEntry?
    ) -> AppSettings {
        guard settings.localASRModelID == id else { return settings }
        var updated = settings
        if let replacement {
            updated.localASRModelID = replacement.id
            updated.localASRModelPath = replacement.installedURL.path
            return updated
        }
        updated.localASRModelID = ""
        updated.localASRModelPath = ""
        updated.localASREnabled = false
        if updated.subtitleRecognitionMode == .alwaysLocal {
            updated.subtitleRecognitionMode = .automatic
        }
        return updated
    }
}

/// The first model, when recognition on this Mac is set up and the settings point at none
/// that is there. A model already on this Mac is used without asking; otherwise the person
/// picks one to download, and that one becomes the model in use.
enum RecognitionFirstModel {
    /// Models already on this Mac, in the order to try them (each is checked before it is
    /// used): the recommended one, then the largest that fits this Mac's memory, then the
    /// rest from smallest up. Empty: nothing to use, the person picks one.
    static func adoptionOrder(
        onDisk: [ASRModelInfo],
        customIDs: Set<String> = [],
        recommendedID: String,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> [ASRModelInfo] {
        func requiredMB(_ model: ASRModelInfo) -> Int {
            customIDs.contains(model.id)
                ? RecognitionModelPresentation.estimatedMemoryMB(fileSizeBytes: model.sizeBytes)
                : model.memoryRequiredMB
        }
        let recommended = onDisk.filter { $0.id == recommendedID }
        let others = onDisk.filter { $0.id != recommendedID }
        let fitting = others
            .filter { !RecognitionModelPresentation.isMemoryTight(requiredMB: requiredMB($0), physicalMemoryBytes: physicalMemoryBytes) }
            .sorted { $0.sizeBytes > $1.sizeBytes }
        let tight = others
            .filter { model in !fitting.contains { $0.id == model.id } }
            .sorted { $0.sizeBytes < $1.sizeBytes }
        return recommended + fitting + tight
    }

    /// A row the picker can download: not one this Mac has no room for.
    static func canDownload(_ row: RecognitionModelRow) -> Bool {
        !row.entry.isInstalled && row.entry.installState != .insufficientDiskSpace
    }

    /// The row picked when the list opens: the recommended one, else the smallest that
    /// fits this Mac, else the smallest there is room for. Nil when none can be downloaded.
    static func initialSelection(_ rows: [RecognitionModelRow]) -> String? {
        let downloadable = rows.filter(canDownload)
        return (downloadable.first { $0.isRecommended }
            ?? downloadable.first { !$0.isMemoryTight }
            ?? downloadable.first)?.id
    }

    /// The selection to keep when the list is read again (a download was cancelled, or
    /// failed): the person's own pick while it can still be downloaded.
    static func selection(keeping current: String?, in rows: [RecognitionModelRow]) -> String? {
        if let current, let row = rows.first(where: { $0.id == current }), canDownload(row) { return current }
        return initialSelection(rows)
    }

    /// The settings once the picked model is downloaded: it is the model in use and
    /// recognition is on. How subtitles are made changes only when the recognition program
    /// is there too (`targetMode`); without it the mode is left as it was.
    static func settings(
        _ settings: AppSettings,
        afterDownload outcome: LocalRecognitionModelDownload.Outcome,
        targetMode: SubtitleRecognitionMode?
    ) -> AppSettings {
        var updated = settings
        updated.localASRModelID = outcome.modelID
        updated.localASRModelPath = outcome.installedPath
        updated.localASREnabled = true
        if let targetMode {
            updated.subtitleRecognitionMode = targetMode
        }
        return updated
    }
}

/// A model a reprocess can be asked to use.
struct RecognitionModelOption: Identifiable, Equatable {
    /// The model id the option stands for; "" is "the current model".
    let id: String
    let name: String
}

extension RecognitionModelPresentation {
    /// This app's models: the models folder in its support folder.
    static func appLibrary() -> ASRModelLibrary {
        ASRModelLibrary.withAddedModels(directoryURL: appModelsDirectory)
    }

    static var appModelsDirectory: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    /// Installed models by name: built-in ones in list order, then the added ones.
    static func installedOptions(library: ASRModelLibrary, _ t: (String) -> String) -> [RecognitionModelOption] {
        let onDisk = library.modelsOnDisk()
        let builtIn = builtIn.compactMap { presentation in
            onDisk.contains { $0.id == presentation.id }
                ? RecognitionModelOption(id: presentation.id, name: presentation.displayName(t))
                : nil
        }
        let added = onDisk.filter { library.isCustom($0) }.map { RecognitionModelOption(id: $0.id, name: $0.displayName) }
        return builtIn + added
    }

    /// The reprocess menu. The model the version was made with stays selected, so opening
    /// the options changes nothing: when it is no longer installed (or was never one that
    /// can be picked, such as an old placeholder) it is listed as the deleted original;
    /// when the version names none, as the current model.
    static func reprocessOptions(
        installed: [RecognitionModelOption],
        original: String?,
        currentModelName: String?,
        _ t: (String) -> String
    ) -> [RecognitionModelOption] {
        let recorded = original?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if recorded.isEmpty {
            let current = currentModelName ?? t(L.Models.noModel)
            return [RecognitionModelOption(id: "", name: t(L.Models.currentOther).replacingOccurrences(of: "%@", with: current))]
                + installed
        }
        if installed.contains(where: { $0.id == recorded }) { return installed }
        return [RecognitionModelOption(id: recorded, name: t(L.Models.originalMissing))] + installed
    }

    /// The model menu is offered only for a new pass over a finished video whose subtitles
    /// come from recognition on this Mac.
    static func showsReprocessModelPicker(isQueued: Bool, subtitleMode: ChineseSubtitleMode, subtitleSource: String?) -> Bool {
        !isQueued && subtitleMode != .off && subtitleSource == SubtitleSourceKind.localASR.rawValue
    }
}

/// The models the person added, for naming them outside Settings (the inspector, the
/// reprocess options). Read again only when their list changes on disk.
final class AddedRecognitionModels: @unchecked Sendable {
    static let shared = AddedRecognitionModels()

    private let lock = NSLock()
    private var stamp: Date?
    private var models: [ASRModelInfo] = []

    func current(modelsDirectory: URL = RecognitionModelPresentation.appModelsDirectory) -> [ASRModelInfo] {
        let registry = CustomASRModelRegistry(
            directoryURL: modelsDirectory.appendingPathComponent(ASRModelLibrary.customFolderName, isDirectory: true)
        )
        let attributes = try? FileManager.default.attributesOfItem(atPath: registry.fileURL.path)
        let modified = attributes?[.modificationDate] as? Date
        return lock.withLock {
            if modified == stamp { return models }
            stamp = modified
            models = modified == nil ? [] : registry.load().map(\.modelInfo)
            return models
        }
    }
}
