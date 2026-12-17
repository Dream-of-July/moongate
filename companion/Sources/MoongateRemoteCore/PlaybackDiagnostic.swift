import Foundation

/// Only fixed categories and numbers may enter the exportable playback log.
/// Both descriptions and custom NSError domains can contain paths or URLs.
public enum PlaybackDiagnostic {
    public static func errorCode(_ error: Error) -> String {
        let value = error as NSError
        return code(domain: value.domain, number: value.code)
    }

    public static func code(domain: String, number: Int) -> String {
        let kind: String
        switch domain {
        case NSURLErrorDomain: kind = "URL"
        case NSCocoaErrorDomain: kind = "Cocoa"
        case NSPOSIXErrorDomain: kind = "POSIX"
        case "AVFoundationErrorDomain": kind = "AV"
        case "CoreMediaErrorDomain": kind = "Media"
        case NSOSStatusErrorDomain: kind = "OSStatus"
        default: kind = "Other"
        }
        return "\(kind) \(number)"
    }
}
