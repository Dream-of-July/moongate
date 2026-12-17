import XCTest
@testable import MoongateCore

/// Names spelled as the video's own information spells them, in the recognized line and
/// in its translation. Cases come from a real local-recognition run of a YOASOBI talk
/// (title 「YOASOBIの曲の作り方 徹底解説 【KILLA】【データ全部見せます】【DTM】」).
final class SubtitleNameSpellingTests: XCTestCase {
    private let title = "YOASOBIの曲の作り方 徹底解説 【KILLA】【データ全部見せます】【DTM】"

    // MARK: Names from the video information

    func testNamesAreTheLatinWordsOfTitleChannelAndDescriptionWithoutAddresses() {
        let names = SubtitleNameSpelling.names(
            title: title,
            channel: "YOASOBI",
            description: "Ayase / ikura\nhttps://www.yoasobi-music.jp/ @YOASOBI_staff\nMusic: Ayase"
        )
        XCTAssertEqual(names.map(\.spelling), ["YOASOBI", "KILLA", "DTM", "Ayase", "ikura", "Music"])
        XCTAssertEqual(names.map(\.fromTitleOrChannel), [true, true, true, false, false, false])
    }

    func testNoVideoInformationMeansNoNames() {
        XCTAssertTrue(SubtitleNameSpelling.names(title: nil, channel: nil, description: nil).isEmpty)
        XCTAssertTrue(SubtitleNameSpelling.names(title: "曲の作り方", channel: "  ", description: "").isEmpty)
    }

    // MARK: Latin spellings

    func testLatinPiecesSplitByRecognitionAreJoinedToTheVideoSpelling() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: nil)
        XCTAssertEqual(
            SubtitleNameSpelling.unifyLatinSpellings("こんばんは YO AS O BI のあやせです", names: names),
            "こんばんは YOASOBI のあやせです"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyLatinSpellings("あやせの D TM 講座の生", names: names),
            "あやせの DTM 講座の生"
        )
        XCTAssertEqual(SubtitleNameSpelling.unifyLatinSpellings("yoasobi 史上最", names: names), "YOASOBI 史上最")
        // Latin words that are not names of this video stay as recognized.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyLatinSpellings("いってる OK OK OK ちょっと You Tube に", names: names),
            "いってる OK OK OK ちょっと You Tube に"
        )
    }

    func testLowercaseNameIsNotRecasedAndOtherWordsAreLeftAlone() {
        let names = SubtitleNameSpelling.names(title: nil, channel: nil, description: "ikura Music")
        // "music" is an ordinary word: no case change for names with fewer than two capitals.
        XCTAssertEqual(SubtitleNameSpelling.unifyLatinSpellings("music by IKURA", names: names), "music by IKURA")
        XCTAssertEqual(SubtitleNameSpelling.unifyLatinSpellings("i ku ra です", names: names), "ikura です")
    }

    func testTranslationGetsLatinPiecesJoinedToo() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: nil)
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("YO AS O BI史上最长的一次录音", names: names, variants: []),
            "YOASOBI史上最长的一次录音"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("这是 YO AS O BI 的新曲", names: names, variants: []),
            "这是 YOASOBI 的新曲"
        )
        // Two spaces apart is not one word split by recognition.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("YO  AS O BI", names: names, variants: []),
            "YO  AS O BI"
        )
    }

#if canImport(Darwin)
    private let reader = TokenizerLyricsReadingNormalizer()

    // MARK: Spellings by reading (system Japanese tokenizer)

    func testTitleNameReplacesHiraganaAndKanjiReadingsBeforeTranslation() {
        let names = SubtitleNameSpelling.names(title: title, channel: "Ayase", description: nil)
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("その当日なんですが夜遊び新曲キラガ配信", names: names, normalizer: reader),
            "その当日なんですがYOASOBI新曲キラガ配信",
            "katakana キラ waits for the translation (it could be a loanword)"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("全部綾瀬のアレでやるのが", names: names, normalizer: reader),
            "全部Ayaseのアレでやるのが"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("以上よあそびでした", names: names, normalizer: reader),
            "以上YOASOBIでした",
            "a name read across two recognized words (よ + あそび)"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("こんばんは YO AS O BI のあやせです", names: names, normalizer: reader),
            "こんばんは YOASOBI のAyaseです"
        )
    }

    func testDescriptionNameWaitsForTheTranslationOfThatLine() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: "Ayase ikura")
        // Before translation only title/channel names are used.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("あやせのデモの段階です", names: names, normalizer: reader),
            "あやせのデモの段階です"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "あやせのデモの段階です", translation: "Ayase的demo阶段", names: names, normalizer: reader
            ),
            "Ayaseのデモの段階です"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "かけてない取ったイクラの声を乗けて", translation: "放上ikura的声音", names: names, normalizer: reader
            ),
            "かけてない取ったikuraの声を乗けて"
        )
        // The translation does not use the name: the word is left as recognized.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "あやせのデモの段階です", translation: "这是demo阶段", names: names, normalizer: reader
            ),
            "あやせのデモの段階です"
        )
    }

    func testOrdinaryWordsThatReadLikeANameStayAsRecognized() {
        let names = SubtitleNameSpelling.names(title: "ikura Video KILLA", channel: nil, description: nil)
        // いくら "however much": a degree phrase follows.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("いくらでも作れる", names: names, normalizer: reader),
            "いくらでも作れる"
        )
        // The same word as a name.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyBeforeTranslation("ボカルはいくらは変わらない", names: names, normalizer: reader),
            "ボカルはikuraは変わらない"
        )
        // A katakana loanword is replaced only when the translation uses the name.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "ビデオを撮った", translation: "拍了视频", names: names, normalizer: reader
            ),
            "ビデオを撮った"
        )
        // A longer word that merely contains the reading is a different word.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "キラキラしてる", translation: "KILLA闪闪发光", names: names, normalizer: reader
            ),
            "キラキラしてる"
        )
    }

    func testAMisheardSpellingThatReadsDifferentlyIsNotForcedOntoAName() {
        let names = SubtitleNameSpelling.names(title: nil, channel: "Ayase", description: nil)
        // ヤセ reads "yase", not "ayase": nothing in the video information spells it.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "これがヤセだジャーン", translation: "这就是Ayase，锵——", names: names, normalizer: reader
            ),
            "これがヤセだジャーン"
        )
    }

    func testVariantsListTheRecognizedSpellingsOfNamesTheTranscriptUses() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: "Ayase ikura Piano")
        let variants = SubtitleNameSpelling.variants(
            in: [
                "こんばんは YO AS O BI のあやせですいくらです",
                "その当日なんですが夜遊び新曲キラガ配信",
                "全部綾瀬のアレでやるのが",
                "ピアノとかもこれ一個",
                "ヨアソビらしいじゃないけど",
            ],
            names: names,
            normalizer: reader
        )
        let byName = Dictionary(uniqueKeysWithValues: variants.map { ($0.name.spelling, $0.spellings) })
        XCTAssertEqual(byName["YOASOBI"], ["YO AS O BI", "夜遊び", "ヨアソビ"])
        XCTAssertEqual(byName["Ayase"], ["あやせ", "綾瀬"])
        XCTAssertEqual(byName["ikura"], ["いくら"])
        // Only ever matched by a katakana loanword: not a name to tell the translator about.
        XCTAssertNil(byName["Piano"])
        // KILLA is only matched by katakana here; it stays out of the list (the title is shown anyway).
        XCTAssertNil(byName["KILLA"])
    }

    func testCopiedRecognizedSpellingInTheTranslationTakesTheVideoSpelling() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: nil)
        let variants = SubtitleNameSpelling.variants(
            in: ["その当日なんですが夜遊び新曲キラガ配信"], names: names, normalizer: reader
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("当天，新曲《夜遊び》数字发行", names: names, variants: variants),
            "当天，新曲《YOASOBI》数字发行"
        )
    }

    func testSpellingUsedElsewhereIsReplacedWhereWordBreaksMissIt() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: "Ayase ikura")
        let variants = [SubtitleNameSpelling.Variants(
            name: try! XCTUnwrap(names.first { $0.spelling == "Ayase" }), spellings: ["あやせ", "綾瀬"])]
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "YOASOBIのコンポザあやせですって", translation: "也就是Ayase",
                names: names, variants: variants, normalizer: reader),
            "YOASOBIのコンポザAyaseですって"
        )
        // Only where the translation of that line says the name.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "YOASOBIのコンポザあやせですって", translation: "也就是作曲的那位",
                names: names, variants: variants, normalizer: reader),
            "YOASOBIのコンポザあやせですって"
        )
    }

    func testCopiedKatakanaThatReadsAsATitleNameTakesTheName() {
        let names = SubtitleNameSpelling.names(title: title, channel: nil, description: nil)
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("这次キラ乐曲的原作小说", names: names, variants: [], normalizer: reader),
            "这次KILLA乐曲的原作小说"
        )
        // Not inside a longer katakana word, and not without a normalizer.
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("完全变成キラキラ的", names: names, variants: [], normalizer: reader),
            "完全变成キラキラ的"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("这次キラ乐曲", names: names, variants: []),
            "这次キラ乐曲"
        )
        // A description name is not enough.
        let weak = SubtitleNameSpelling.names(title: nil, channel: nil, description: "KILLA")
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("这次キラ乐曲", names: weak, variants: [], normalizer: reader),
            "这次キラ乐曲"
        )
        // Two names side by side stay two words.
        let both = SubtitleNameSpelling.names(title: title, channel: "Ayase", description: nil)
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "キラあやせデモというタイトルに", translation: "标题定为「KILLA Ayase demo」",
                names: both,
                variants: [SubtitleNameSpelling.Variants(
                    name: try! XCTUnwrap(both.first { $0.spelling == "Ayase" }), spellings: ["あやせ"])],
                normalizer: reader),
            "KILLA Ayaseデモというタイトルに"
        )
        XCTAssertEqual(
            SubtitleNameSpelling.unifyTranslation("「キラAyase demo」", names: both, variants: [], normalizer: reader),
            "「KILLA Ayase demo」"
        )
        // The recognized line then follows the translation.
        let translation = SubtitleNameSpelling.unifyTranslation(
            "标题定为「キラ Ayase demo ツミキ fix」", names: names, variants: [], normalizer: reader)
        XCTAssertEqual(translation, "标题定为「KILLA Ayase demo ツミキ fix」")
        XCTAssertEqual(
            SubtitleNameSpelling.unifyAfterTranslation(
                source: "今回のキラの楽曲", translation: "这次KILLA的乐曲", names: names, normalizer: reader),
            "今回のKILLAの楽曲"
        )
    }
#endif
}
