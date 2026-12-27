import Foundation

/// A native file picker suspends the add popover without ending the draft.
@MainActor
struct AddPresentation {
    private struct PickerSession {
        let id = UUID()
        let suspended: AddPopoverModel?
    }

    private(set) var popover: AddPopoverModel?
    private(set) var owner = UUID()
    private var picker: PickerSession?
    private var deferredPopovers: [AddPopoverModel] = []

    init(popover: AddPopoverModel? = nil) { self.popover = popover }

    var isChoosingFiles: Bool { picker != nil }
    var isPopoverPresented: Bool { popover != nil && !isChoosingFiles }

    /// A Finder drop adds another batch; it does not replace a draft or jump
    /// ahead of a batch already queued for confirmation.
    @discardableResult
    mutating func offerPopover(_ draft: AddPopoverModel, isFinderDrop: Bool = false) -> Bool {
        if !draft.isImportingFiles,
           popover?.isImportingFiles == true || (popover == nil && deferredPopovers.first?.isImportingFiles == false) {
            guard !draft.links.isEmpty else { return false }
            if let index = deferredPopovers.firstIndex(where: { !$0.isImportingFiles }) {
                let nextLinks = deferredPopovers.remove(at: index)
                nextLinks.append(draft.linkText)
                deferredPopovers.insert(nextLinks, at: 0)
            } else {
                deferredPopovers.insert(draft, at: 0)
            }
            return false
        }
        if isChoosingFiles || (isFinderDrop && (popover != nil || !deferredPopovers.isEmpty)) {
            deferredPopovers.append(draft)
            return false
        }
        setPopover(draft)
        return true
    }

    @discardableResult
    mutating func dismissPopover(ownedBy id: UUID) -> Bool {
        guard id == owner, isPopoverPresented else { return false }
        setPopover(nil)
        return true
    }

    mutating func offerDeferredPopoverIfIdle() {
        guard !isChoosingFiles, popover == nil, !deferredPopovers.isEmpty else { return }
        setPopover(deferredPopovers.removeFirst())
    }

    mutating func beginFilePicker() -> UUID? {
        guard picker == nil else { return nil }
        let session = PickerSession(suspended: popover)
        picker = session
        owner = UUID() // Late dismissal of the suspended surface cannot clear its draft.
        return session.id
    }

    func ownsFilePicker(_ id: UUID) -> Bool { picker?.id == id }

    private mutating func setPopover(_ draft: AddPopoverModel?) {
        popover = draft
        owner = UUID()
    }

    /// nil is Cancel (including Esc); OK can also produce no usable files.
    /// Only a usable selection replaces the draft, with an unsubmitted import.
    mutating func finishFilePicker(
        _ selection: [URL]?,
        ownedBy id: UUID,
        isReadable: (URL) -> Bool = { url in
            let file = url.resolvingSymlinksInPath()
            return (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                && FileManager.default.isReadableFile(atPath: file.path)
        },
        makeImport: ([URL]) -> AddPopoverModel
    ) -> (rejected: [URL], unreadable: URL?) {
        guard let session = picker, session.id == id else { return ([], nil) }
        let (videos, rejected) = LocalVideoImport.partition(selection ?? [])
        var unreadable: URL?
        let readable = videos.filter { video in
            if isReadable(video) { return true }
            if unreadable == nil { unreadable = video }
            return false
        }
        picker = nil
        setPopover(readable.isEmpty ? session.suspended : makeImport(readable))
        offerDeferredPopoverIfIdle()
        return (rejected, unreadable)
    }
}
