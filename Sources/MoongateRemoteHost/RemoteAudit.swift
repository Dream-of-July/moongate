import Foundation
import MoongateRemoteCore

/// One diagnostic line for each thing a phone did on this Mac, so a run, a
/// payment or a removal can be traced to the phone or to the Mac. Never a
/// link, a code or an address: only a short device id, counts, the action
/// and what was paid.
enum RemoteAudit {
    /// The first characters of the phone's endpoint id: enough to tell two
    /// phones apart in the log.
    static func shortID(_ deviceID: String) -> String {
        String(deviceID.prefix(10))
    }

    static func added(_ count: Int, by deviceID: String, paid steps: [AddPreview.PaidStep], service: String?) -> String {
        "phone \(shortID(deviceID)) added \(count) link\(count == 1 ? "" : "s")" + paidSuffix(steps, service)
    }

    static func control(_ action: RemoteTask.Action, task taskID: String, by deviceID: String,
                        paid steps: [AddPreview.PaidStep], service: String?) -> String {
        "phone \(shortID(deviceID)) \(action.rawValue) task \(taskID)" + paidSuffix(steps, service)
    }

    static func reprocessed(by deviceID: String, paid steps: [AddPreview.PaidStep], service: String?) -> String {
        "phone \(shortID(deviceID)) reprocessed a video" + paidSuffix(steps, service)
    }

    private static func paidSuffix(_ steps: [AddPreview.PaidStep], _ service: String?) -> String {
        guard !steps.isEmpty else { return "" }
        return ", paid: " + steps.map(\.rawValue).joined(separator: "+") + (service.map { " via \($0)" } ?? "")
    }
}
