import AppKit

enum PlayerKeys {
    enum Responder: Equatable {
        case textEditor, control, slider, list, other
    }

    /// The bar's control with the keyboard's focus. SwiftUI's focus does not
    /// show in the window's first responder.
    enum BarFocus: Equatable { case button, volume }

    enum Action: Equatable {
        case togglePlayback, skip(Double), volume(Double), mute, fullScreen, close, wake
    }

    @MainActor
    static func responder(_ responder: NSResponder?) -> Responder {
        if let text = responder as? NSTextView { return text.isEditable ? .textEditor : .other }
        if let field = responder as? NSTextField, field.isEditable { return .textEditor }
        if responder is NSTableView || responder is NSCollectionView { return .list }
        if responder is NSSlider { return .slider }
        if responder is NSControl { return .control }
        // SwiftUI controls may have a hosting view as their first responder.
        if let view = responder as? NSView {
            switch view.accessibilityRole() {
            case .button, .checkBox, .popUpButton, .radioButton: return .control
            case .slider: return .slider
            case .table, .list, .outline: return .list
            case .textField, .textArea: return .textEditor
            default: break
            }
        }
        return .other
    }

    static let spaceKeyCode: UInt16 = 49

    static func spacePlaysOrPauses(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isRepeat: Bool, responder: Responder
    ) -> Bool {
        keyCode == spaceKeyCode && !isRepeat && (responder == .other || responder == .list)
            && modifiers.intersection([.command, .option, .control, .shift]).isEmpty
    }

    static func action(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isRepeat: Bool, responder: Responder,
        windowIsKey: Bool, hasSheet: Bool, menuOpen: Bool, fullScreen: Bool, barFocus: BarFocus? = nil
    ) -> Action? {
        guard windowIsKey, !hasSheet, !menuOpen, responder != .textEditor,
              modifiers.intersection([.command, .control, .option]).isEmpty else { return nil }
        if keyCode == 48 { return .wake } // Tab and Shift-Tab still traverse.
        guard !modifiers.contains(.shift) else { return nil }
        // Space presses the focused button; the arrows turn the focused volume.
        if barFocus == .button, keyCode == spaceKeyCode { return nil }
        if barFocus == .volume, (123...126).contains(keyCode) { return nil }
        if (123...126).contains(keyCode) {
            guard responder != .slider && responder != .list && responder != .control else { return nil }
            switch keyCode {
            case 123: return .skip(-10)
            case 124: return .skip(10)
            case 125: return .volume(-0.05)
            default: return .volume(0.05)
            }
        }
        guard !isRepeat else { return nil }
        switch keyCode {
        case spaceKeyCode:
            return spacePlaysOrPauses(keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat,
                                      responder: responder) ? .togglePlayback : nil
        case 46: return .mute
        case 3: return .fullScreen
        case 53: return PlayerEscape.decide(isFullScreen: fullScreen) == .exitFullScreen ? .fullScreen : .close
        default: return nil
        }
    }
}

enum PlayerEscape: Equatable {
    case exitFullScreen, closeWindow

    static func decide(isFullScreen: Bool) -> PlayerEscape {
        isFullScreen ? .exitFullScreen : .closeWindow
    }
}
