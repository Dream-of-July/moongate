import Foundation

/// The two switches of the subtitle menu in the player: translations of
/// on-screen text, and term glosses. Burning and exporting a video follow the
/// same switches, so the picture matches what the player shows.
public enum ScreenTextPreferences {
    /// `UserDefaults` key: on-screen text translations are shown.
    public static let showsScreenTextKey = "player.screenText"
    /// `UserDefaults` key: term glosses are shown.
    public static let showsGlossesKey = "player.glosses"

    /// On until the person turns it off.
    public static func showsScreenText(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: showsScreenTextKey) as? Bool ?? true
    }

    /// On until the person turns it off.
    public static func showsGlosses(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: showsGlossesKey) as? Bool ?? true
    }
}
