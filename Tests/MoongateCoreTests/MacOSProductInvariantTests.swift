import Foundation
import XCTest

/// Whole-tree product invariants for the macOS app.
///
/// These checks read source text and deliberately avoid pinning any particular
/// view structure, so the interface can be redesigned without touching them.
/// They only import XCTest and Foundation, so they also run on Linux.
final class MacOSProductInvariantTests: XCTestCase {
    // MARK: - The legacy interface stays gone

    func testLegacyInterfaceAndItsFeatureFlagAreGone() throws {
        let deletedFiles = [
            "QueueOverlayView.swift",
            "QueueSectionView.swift",
            "QueueItemView.swift",
            "SummaryView.swift",
            "SplitLayoutView.swift",
            "PreparationCenterView.swift",
        ]
        for name in deletedFiles {
            let path = appDirectory().appendingPathComponent(name).path
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), "\(name) was removed with the legacy interface")
        }

        let retiredMarkers = [
            "libraryWorkspace.enabled",
            "experimental.splitLayout",
            "useLibraryWorkspace",
            "legacyBody",
        ]
        for file in try appSources() {
            for marker in retiredMarkers {
                XCTAssertFalse(file.text.contains(marker), "\(file.name) still mentions \(marker)")
            }
        }
    }

    // MARK: - Secrets are never logged

    func testCookieAndTokenValuesAreNeverLogged() throws {
        let logCall = try NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_])(print|debugPrint|dump|NSLog|os_log)\\("
        )
        let sensitiveWords = ["cookie", "token", "authorization", "password", "secret", "apikey", "api_key"]

        for file in try appSources() {
            for (index, line) in file.text.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                guard logCall.firstMatch(in: line, range: range) != nil else { continue }
                let lowered = line.lowercased()
                for word in sensitiveWords {
                    XCTAssertFalse(
                        lowered.contains(word),
                        "\(file.name):\(index + 1) logs something that looks like a credential (\(word))"
                    )
                }
            }
        }
    }

    // MARK: - User-visible text goes through the localization tables

    func testViewsDoNotHardcodeChineseText() throws {
        // Files that still build user-facing text inline with
        // `CoreL10n.text(en:zhHans:zhHant:)`. This list may only shrink.
        let inlineTrilingualFiles: Set<String> = ["QueueManager.swift"]

        for file in try appSources() where !inlineTrilingualFiles.contains(file.name) {
            let offenders = Self.stringLiterals(in: file.text).filter(Self.containsHan)
            XCTAssertTrue(
                offenders.isEmpty,
                "\(file.name) hardcodes Chinese text instead of using a localization key: \(offenders.prefix(3))"
            )
        }
    }

    func testEveryReferencedLocalizationKeyIsDeclared() throws {
        let declared = try declaredLocalizationKeys()
        XCTAssertFalse(declared.isEmpty)

        let reference = try NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_.])L\\.([A-Z][A-Za-z0-9]*)\\.([a-z][A-Za-z0-9_]*)"
        )
        var missing = Set<String>()
        for file in try swiftSources(under: packageRoot().appendingPathComponent("Sources")) {
            let text = file.text as NSString
            let matches = reference.matches(in: file.text, range: NSRange(location: 0, length: text.length))
            for match in matches {
                let key = text.substring(with: match.range(at: 1)) + "." + text.substring(with: match.range(at: 2))
                if !declared.contains(key) {
                    missing.insert("L.\(key) (\(file.name))")
                }
            }
        }
        XCTAssertTrue(missing.isEmpty, "Referenced but not declared in LocalizationKeys.swift: \(missing.sorted())")
    }

    func testEveryDeclaredKeyAppearsExactlyOnceInEachLanguageTable() throws {
        let declared = try declaredLocalizationKeys()
        let entry = try NSRegularExpression(
            pattern: "^\\s*L\\.([A-Z][A-Za-z0-9]*)\\.([a-z][A-Za-z0-9_]*):",
            options: [.anchorsMatchLines]
        )

        for table in ["Strings.en.swift", "Strings.zhHans.swift", "Strings.zhHant.swift"] {
            let source = try String(contentsOf: localizationDirectory().appendingPathComponent(table), encoding: .utf8)
            let text = source as NSString
            var counts: [String: Int] = [:]
            for match in entry.matches(in: source, range: NSRange(location: 0, length: text.length)) {
                let key = text.substring(with: match.range(at: 1)) + "." + text.substring(with: match.range(at: 2))
                counts[key, default: 0] += 1
            }

            // A duplicated dictionary key compiles but traps the first time the table is read.
            let duplicated = counts.filter { $0.value > 1 }.keys.sorted()
            XCTAssertTrue(duplicated.isEmpty, "\(table) lists these keys more than once: \(duplicated)")

            let untranslated = declared.subtracting(counts.keys).sorted()
            XCTAssertTrue(untranslated.isEmpty, "\(table) has no entry for: \(untranslated)")

            let undeclared = Set(counts.keys).subtracting(declared).sorted()
            XCTAssertTrue(undeclared.isEmpty, "\(table) has entries for undeclared keys: \(undeclared)")
        }
    }

    /// The app calls itself 月之门 / Moongate, never "App", "本 App", "应用" or "the app".
    /// Other apps may still be called that ("默认 App", "其他 App"), 应用到 means "apply to",
    /// and Apple Intelligence is a product name.
    func testTheTablesNameTheAppOneWay() throws {
        let rules: [(table: String, otherApps: [String], selfNames: [String])] = [
            ("Strings.en.swift", ["Default App", "Another App"], [#"(?i)\bapp\b"#]),
            ("Strings.zhHans.swift", ["默认 App", "其他 App"], ["App(?!le)", "应用(?![到于])"]),
            ("Strings.zhHant.swift", ["預設 App", "其他 App"], ["App(?!le)", "應用(?![到於])"]),
        ]
        let entry = try NSRegularExpression(pattern: #"^\s*(L\.[A-Za-z0-9_.]+): "(.*)",$"#, options: [.anchorsMatchLines])
        for rule in rules {
            let source = try String(contentsOf: localizationDirectory().appendingPathComponent(rule.table), encoding: .utf8)
            let text = source as NSString
            let selfNames = try rule.selfNames.map { try NSRegularExpression(pattern: $0) }
            var offenders: [String] = []
            for match in entry.matches(in: source, range: NSRange(location: 0, length: text.length)) {
                var value = text.substring(with: match.range(at: 2))
                for name in rule.otherApps { value = value.replacingOccurrences(of: name, with: "") }
                let range = NSRange(location: 0, length: (value as NSString).length)
                if selfNames.contains(where: { $0.firstMatch(in: value, range: range) != nil }) {
                    offenders.append(text.substring(with: match.range(at: 1)))
                }
            }
            XCTAssertTrue(offenders.isEmpty, "\(rule.table) calls the app something other than its name: \(offenders)")
        }
    }

    /// English asks for another try one way, as the Chinese tables do (请再试一次).
    func testEnglishAsksToTryAgainOneWay() throws {
        let source = try String(contentsOf: localizationDirectory().appendingPathComponent("Strings.en.swift"), encoding: .utf8)
        let offenders = source.components(separatedBy: "\n").filter { $0.localizedCaseInsensitiveContains("please try again") }
        XCTAssertTrue(offenders.isEmpty, "Use \"Try again.\" like the rest of the table: \(offenders)")
    }

    // MARK: - Source loading

    private struct SourceFile {
        let name: String
        let text: String
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func appDirectory() -> URL {
        packageRoot().appendingPathComponent("Sources").appendingPathComponent("Moongate")
    }

    private func localizationDirectory() -> URL {
        packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateMobileCore")
            .appendingPathComponent("Localization")
    }

    /// Every Swift file of the macOS app target.
    private func appSources() throws -> [SourceFile] {
        let files = try swiftSources(under: appDirectory())
        XCTAssertFalse(files.isEmpty)
        return files
    }

    private func swiftSources(under directory: URL) throws -> [SourceFile] {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var files: [SourceFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            files.append(SourceFile(name: url.lastPathComponent, text: text))
        }
        return files.sorted { $0.name < $1.name }
    }

    /// `Area.name` for every `public static let name` inside `public enum Area` of `enum L`.
    private func declaredLocalizationKeys() throws -> Set<String> {
        let source = try String(
            contentsOf: localizationDirectory().appendingPathComponent("LocalizationKeys.swift"),
            encoding: .utf8
        )
        let areaPattern = try NSRegularExpression(pattern: "^\\s*public enum ([A-Za-z0-9_]+)")
        let keyPattern = try NSRegularExpression(pattern: "^\\s*public static let ([A-Za-z0-9_]+)\\s*=")

        var keys = Set<String>()
        var area = ""
        for line in source.components(separatedBy: "\n") {
            let text = line as NSString
            let range = NSRange(location: 0, length: text.length)
            if let match = areaPattern.firstMatch(in: line, range: range) {
                area = text.substring(with: match.range(at: 1))
            } else if let match = keyPattern.firstMatch(in: line, range: range) {
                keys.insert(area + "." + text.substring(with: match.range(at: 1)))
            }
        }
        return keys
    }

    // MARK: - String literal scanning

    private static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3400...0x9FFF).contains(scalar.value)
        }
    }

    /// The contents of every string literal in `source`, ignoring comments.
    /// A small scanner is enough here: it understands line and block comments,
    /// escapes, interpolation and multi-line literals.
    static func stringLiterals(in source: String) -> [String] {
        let characters = Array(source)
        let count = characters.count
        var literals: [String] = []
        var index = 0

        func starts(with token: String, at position: Int) -> Bool {
            let tokenCharacters = Array(token)
            guard position + tokenCharacters.count <= count else { return false }
            for offset in 0..<tokenCharacters.count where characters[position + offset] != tokenCharacters[offset] {
                return false
            }
            return true
        }

        while index < count {
            if starts(with: "//", at: index) {
                while index < count, characters[index] != "\n" { index += 1 }
                continue
            }
            if starts(with: "/*", at: index) {
                index += 2
                while index < count, !starts(with: "*/", at: index) { index += 1 }
                index = min(count, index + 2)
                continue
            }
            if starts(with: "\"\"\"", at: index) {
                var end = index + 3
                while end < count, !starts(with: "\"\"\"", at: end) { end += 1 }
                literals.append(String(characters[min(index + 3, count)..<min(end, count)]))
                index = min(count, end + 3)
                continue
            }
            if characters[index] == "\"" {
                var end = index + 1
                var interpolationDepth = 0
                while end < count {
                    let character = characters[end]
                    if character == "\\" {
                        if end + 1 < count, characters[end + 1] == "(" {
                            interpolationDepth += 1
                        }
                        end += 2
                        continue
                    }
                    if interpolationDepth > 0 {
                        if character == "(" {
                            interpolationDepth += 1
                        } else if character == ")" {
                            interpolationDepth -= 1
                        }
                        end += 1
                        continue
                    }
                    if character == "\"" || character == "\n" { break }
                    end += 1
                }
                literals.append(String(characters[min(index + 1, count)..<min(end, count)]))
                index = min(count, end + 1)
                continue
            }
            index += 1
        }
        return literals
    }

    func testStringLiteralScannerIgnoresCommentsAndKeepsLiterals() {
        let sample = """
        // "注释里的文字"
        let a = "plain" /* "块注释" */
        let b = "值 \\(name("x")) 尾"
        """
        let literals = Self.stringLiterals(in: sample)
        XCTAssertEqual(literals.count, 2)
        XCTAssertEqual(literals.first, "plain")
        XCTAssertTrue(Self.containsHan(literals.last ?? ""))
        XCTAssertFalse(literals.contains { $0.contains("注释") || $0.contains("块注释") })
    }
}
