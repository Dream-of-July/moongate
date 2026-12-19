import Foundation

/// Exact oppositions in a small pair of closed spoken-clause grammars, not a
/// sentiment classifier or an attempt to reconstruct a translation. Unmatched
/// replies stay untouched, including ambiguous acknowledgements and ellipses.
enum TranslationAgreementGuard {
    private enum Referent: Equatable {
        case listener, him, her, thirdPerson
    }

    private struct Statement {
        let agrees: Bool
        let refersTo: Referent?
        let contrastedWith: Referent?
    }

    private static let english = try? NSRegularExpression(
        pattern: #"\AI[ \t]+(agree|disagree|do[ \t]+not[ \t]+agree|don['’]t[ \t]+agree)(?:[ \t]+with[ \t]+(you|him|her|them))?(?:[ \t]*,[ \t]*not[ \t]+(him|her))?[.!]?\z"#,
        options: [.caseInsensitive]
    )
    private static let chinese = try? NSRegularExpression(
        pattern: #"\A我[ \t]*(不(?:同意|赞同|贊同|认同|認同)|同意|赞同|贊同|认同|認同)(?:[ \t]*(你们|你們|他们|他們|她们|她們|你|他|她)(?:的(?:意见|意見|观点|觀點|看法))?)?(?:[ \t]*[,，][ \t]*(?:而不是|不是|不(?:同意|赞同|贊同|认同|認同))[ \t]*(他|她))?[。.!！]?\z"#
    )

    static func supports(sourceLanguage: String?, targetLanguage: String) -> Bool {
        guard TranslationLanguage.normalizedScript(sourceLanguage ?? "") == "en" else { return false }
        return TranslationLanguage.normalizedScript(targetLanguage).hasPrefix("zh")
    }

    private static func fields(_ raw: String, grammar: NSRegularExpression?) -> [String]? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard let match = grammar?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1...3).map { group in
            Range(match.range(at: group), in: line).map { String(line[$0]).lowercased() } ?? ""
        }
    }

    private static func referent(_ word: String) -> Referent? {
        switch word {
        case "you", "你", "你们", "你們": return .listener
        case "him", "他": return .him
        case "her", "她": return .her
        case "them", "他们", "他們", "她们", "她們": return .thirdPerson
        default: return nil
        }
    }

    static func losesMeaning(original: String, translation: String) -> Bool {
        guard let a = fields(original, grammar: english),
              let b = fields(translation, grammar: chinese) else { return false }
        let source = Statement(agrees: a[0] == "agree", refersTo: referent(a[1]), contrastedWith: referent(a[2]))
        let target = Statement(agrees: !b[0].hasPrefix("不"), refersTo: referent(b[1]), contrastedWith: referent(b[2]))
        // An independently meaningful contrast is only recognized in "with her, not him"
        // or its exact reverse. Do not read "I agree, not her" as having the same subject.
        if let excluded = source.contrastedWith {
            guard let named = source.refersTo, source.agrees,
                  (named == .her && excluded == .him) || (named == .him && excluded == .her)
            else { return false }
        }
        if let excluded = target.contrastedWith {
            guard let named = target.refersTo, target.agrees,
                  (named == .her && excluded == .him) || (named == .him && excluded == .her)
            else { return false }
        }
        if source.agrees != target.agrees { return true }
        if let a = source.refersTo, let b = target.refersTo {
            // Chinese often omits recoverable pronouns. Only treat incompatible
            // written referents as an error, not plural/singular guesses.
            if (a == .listener) != (b == .listener)
                || (a == .her && b == .him) || (a == .him && b == .her) { return true }
        }
        // An explicit exclusion is part of this cue's speech, not a place
        // to borrow a contrast from the surrounding conversation.
        return source.contrastedWith != target.contrastedWith
    }
}
