import Foundation
import MoongateRemoteCore
import SwiftUI
import UniformTypeIdentifiers

/// A single ZIP keeps the Markdown and its relative images together in Files.
/// Only the explicit system Files action writes an export.
struct SummaryFileExport: FileDocument, Sendable {
    static let readableContentTypes: [UTType] = [.zip]
    let snapshot: SummaryMarkdown

    init(snapshot: SummaryMarkdown) { self.snapshot = snapshot }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try snapshot.zipBytes())
    }
}
