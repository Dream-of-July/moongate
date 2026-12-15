import AppKit
import SwiftUI

/// The transcript's search field: the system's own, so it looks and behaves
/// as search fields do everywhere on the Mac, with its clear button. Esc
/// empties it first, then leaves it, so the next Esc reaches the page.
struct TranscriptSearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    /// A new id (Find on the player page) puts the cursor in the field.
    var focusRequest: UUID?

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        // The clear button sends the action, not a text change.
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.stringValue = text
        field.controlSize = .regular
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != prompt {
            field.placeholderString = prompt
            field.setAccessibilityLabel(prompt)
        }
        if let focusRequest, focusRequest != context.coordinator.handledFocusRequest {
            context.coordinator.handledFocusRequest = focusRequest
            // After this update: the field may only now be in its window.
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var handledFocusRequest: UUID?

        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            searchChanged(field)
        }

        @objc func searchChanged(_ field: NSSearchField) {
            if text.wrappedValue != field.stringValue { text.wrappedValue = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            switch TranscriptInteraction.escape(query: text.wrappedValue) {
            case .clearQuery:
                control.stringValue = ""
                text.wrappedValue = ""
            case .leaveField:
                control.window?.makeFirstResponder(nil)
            }
            return true
        }
    }
}
