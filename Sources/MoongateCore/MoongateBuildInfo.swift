import Foundation

/// Facts about this build that the core needs without the app bundle (the CLI has none).
public enum MoongateBuildInfo {
    /// The release version. A test keeps it equal to the VERSION file at the
    /// repository root, so bumping VERSION without it fails the suite.
    public static let version = "1.0.0-beta.1"

    /// The app's own version when it runs from a bundle, else `version`.
    public static var bundleOrBuildVersion: String {
        let bundled = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        guard let bundled, !bundled.isEmpty else { return version }
        return bundled
    }
}
