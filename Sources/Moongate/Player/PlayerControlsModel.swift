import Foundation
import Observation

/// Event times are monotonic seconds. The surface owns the one-shot timer.
@MainActor
@Observable
final class PlayerControlsModel {
    private(set) var isVisible = true {
        didSet { if oldValue != isVisible { visibilityChanged?() } }
    }
    @ObservationIgnored var visibilityChanged: (() -> Void)?
    private(set) var manuallyHidden = false
    /// The picture's own subtitle gives way to the line under the pointer.
    private(set) var previewing = false
    private(set) var pointerInside = false
    private(set) var deadline: TimeInterval? {
        didSet { if oldValue != deadline { schedule?(deadline) } }
    }
    @ObservationIgnored var schedule: ((TimeInterval?) -> Void)?
    @ObservationIgnored private var picture = false
    @ObservationIgnored private var playing = false
    @ObservationIgnored private var voiceOverEnabled = false
    @ObservationIgnored private var hiddenAt: CGPoint?
    @ObservationIgnored private var holds: Set<PlayerControlsHold> = []
    @ObservationIgnored private var menus: Set<ObjectIdentifier> = []
    @ObservationIgnored private var overButtons = false

    /// Measured from the bottom of the picture area in AppKit coordinates.
    var barFrame: CGRect?
    var bottomLetterbox: CGFloat = 0
    var playerHeight: CGFloat = 0
    var isFullScreen = false

    var barFocus: PlayerKeys.BarFocus? {
        holds.contains(.volumeFocus) ? .volume : holds.contains(.buttonFocus) ? .button : nil
    }
    var menuOpen: Bool { !menus.isEmpty || holds.contains(.menu) }
    private var pinned: Bool { voiceOverEnabled || !holds.isEmpty || !menus.isEmpty || overButtons }
    private var canIdle: Bool { playing && picture && !pinned }

    func playback(hasPicture: Bool, playing: Bool, now: TimeInterval) {
        guard picture != hasPicture || self.playing != playing else { return }
        picture = hasPicture
        self.playing = playing
        wake(now: now)
    }

    func wake(now: TimeInterval) {
        hiddenAt = nil
        if manuallyHidden { manuallyHidden = false }
        if !isVisible { isVisible = true }
        deadline = canIdle ? now + 2.5 : nil
    }

    func moved(to point: CGPoint, now: TimeInterval) {
        if !pointerInside { pointerInside = true }
        if let hiddenAt, hypot(point.x - hiddenAt.x, point.y - hiddenAt.y) <= 4 { return }
        wake(now: now)
    }

    func exited(now: TimeInterval) {
        pointerInside = false
        hiddenAt = nil
        overButtons = false
        if canIdle && isVisible { deadline = now + 0.5 }
    }

    func click(at point: CGPoint, wasVisible: Bool, now: TimeInterval) {
        guard picture, !pinned else { return }
        pointerInside = true
        if !wasVisible { return wake(now: now) }
        hiddenAt = point
        manuallyHidden = true
        isVisible = false
        deadline = nil
    }

    func expire(now: TimeInterval) {
        guard let deadline, now >= deadline, canIdle else { return }
        self.deadline = nil
        isVisible = false
    }

    func hold(_ reason: PlayerControlsHold, _ active: Bool, now: TimeInterval) {
        let changed = active ? holds.insert(reason).inserted : holds.remove(reason) != nil
        if changed { wake(now: now) }
        if previewing != holds.contains(.preview) { previewing.toggle() }
    }

    func menu(_ id: ObjectIdentifier, tracking: Bool, now: TimeInterval) {
        let changed = tracking ? menus.insert(id).inserted : menus.remove(id) != nil
        if changed { wake(now: now) }
    }

    func windowButtons(_ inside: Bool, now: TimeInterval) {
        guard overButtons != inside else { return }
        overButtons = inside
        wake(now: now)
    }

    func voiceOver(_ enabled: Bool, now: TimeInterval) {
        guard voiceOverEnabled != enabled else { return }
        voiceOverEnabled = enabled
        wake(now: now)
    }

    func reset(now: TimeInterval) {
        holds.subtract([.hover, .drag, .menu, .preview])
        if previewing { previewing = false }
        menus.removeAll()
        overButtons = false
        pointerInside = false
        wake(now: now)
    }

    func hidesPointer(windowIsKey: Bool) -> Bool {
        !isVisible && pointerInside && windowIsKey
    }
}
