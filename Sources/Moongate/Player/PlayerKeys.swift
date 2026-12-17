import AppKit
import SwiftUI

/// The player window's own keys. They are not menu shortcuts: a menu sees a
/// key before the text field being typed in, so space and the like would be
/// taken from the transcript's search field and its line editor.
enum PlayerKeys {
    /// What has the keyboard when a key comes in.
    enum Responder: Equatable {
        /// A field or editor being typed in: every key is text there.
        case textEditor
        /// A button, a switch or a pop-up reached with the keyboard: space presses it.
        case control
        /// The picture, a list, the window itself.
        case other
    }

    static func responder(_ responder: NSResponder?) -> Responder {
        if let text = responder as? NSTextView { return text.isEditable ? .textEditor : .other }
        // Lists and tables are controls to AppKit, but space does nothing in them.
        if responder is NSTableView { return .other }
        if responder is NSControl { return .control }
        return .other
    }

    static let spaceKeyCode: UInt16 = 49

    /// Space plays and pauses wherever the keyboard is on the page, except
    /// where it types or presses a button. Held down, it does not flicker.
    static func spacePlaysOrPauses(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, isRepeat: Bool, responder: Responder
    ) -> Bool {
        guard keyCode == spaceKeyCode, !isRepeat, responder == .other else { return false }
        return modifiers.intersection([.command, .option, .control, .shift]).isEmpty
    }
}

/// What Esc does in the player window: a full-screen window leaves full
/// screen first; otherwise the window closes, as ⌘W does. Popovers, sheets,
/// menus and the transcript's search field take their own Esc before it
/// reaches the window.
enum PlayerEscape: Equatable {
    case exitFullScreen
    case closeWindow

    static func decide(isFullScreen: Bool) -> PlayerEscape {
        isFullScreen ? .exitFullScreen : .closeWindow
    }
}
