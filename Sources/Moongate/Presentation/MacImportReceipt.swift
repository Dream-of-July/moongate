import Foundation
import MoongateMobileCore

/// How a local import ended, kept in memory only until the user clears it.
struct MacImportReceipt: Identifiable, Equatable {
    struct Failure: Equatable {
        /// One-based position in the chosen batch, not the narrower failure list.
        let position: Int
        let name: String
        let reason: Reason

        init(position: Int, file: URL, error: Error) {
            self.position = position
            // Do not put absolute paths, system exception text or control codes in the receipt.
            let invisible = CharacterSet.controlCharacters.union(.newlines)
                .subtracting(CharacterSet(charactersIn: "\u{200C}\u{200D}"))
            name = file.lastPathComponent.unicodeScalars
                .map { invisible.contains($0) ? " " : String($0) }
                .joined().trimmingCharacters(in: .whitespaces)
            reason = Reason(error)
        }
    }

    enum Reason: String, Equatable {
        case fileMissing, permission, diskFull, readOnly, other

        init(_ error: Error) {
            let outer = error as NSError
            self = Self.classify(outer)
                ?? (outer.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap(Self.classify)
                ?? .other
        }

        private static func classify(_ error: NSError) -> Self? {
            switch error.domain {
            case NSCocoaErrorDomain:
                switch CocoaError.Code(rawValue: error.code) {
                case .fileNoSuchFile, .fileReadNoSuchFile: return .fileMissing
                case .fileReadNoPermission, .fileWriteNoPermission: return .permission
                case .fileWriteOutOfSpace: return .diskFull
                case .fileWriteVolumeReadOnly: return .readOnly
                default: return nil
                }
            case NSPOSIXErrorDomain:
                switch Int32(exactly: error.code).flatMap(POSIXErrorCode.init(rawValue:)) {
                case .ENOENT: return .fileMissing
                case .EACCES, .EPERM: return .permission
                case .ENOSPC: return .diskFull
                case .EROFS: return .readOnly
                default: return nil
                }
            default: return nil
            }
        }

        var messageKey: String {
            switch self {
            case .fileMissing: L.Import.failureMissing
            case .permission: L.Import.failurePermission
            case .diskFull: L.Import.failureDiskFull
            case .readOnly: L.Import.failureReadOnly
            case .other: L.Import.failureOther
            }
        }
    }

    let id = UUID()
    let importedCount: Int
    let failures: [Failure]
    let usedFallbackLocation: Bool

    var fallbackMessageKey: String? {
        guard usedFallbackLocation else { return nil }
        return importedCount > 0 ? L.Import.fallbackLocation : L.Import.fallbackAttempted
    }

    static func savedUsingFallback(count: Int, language: ResolvedLanguage) -> String {
        if count == 1 {
            return LocalizedStrings.string(L.Import.importedOneUsingFallback, language: language)
        }
        return LocalizedStrings.format(L.Import.importedCountUsingFallback, language: language, [count])
    }

    func summary(language: ResolvedLanguage) -> String {
        if importedCount == 0 {
            return LocalizedStrings.format(L.Import.receiptAllFailed, language: language, [failures.count])
        }
        return LocalizedStrings.format(L.Import.receiptMixed, language: language, [importedCount, failures.count])
    }
}
