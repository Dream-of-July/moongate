import Foundation

/// Every threshold of on-screen text handling, in one place. Boxes and
/// distances are fractions of the picture (0–1, top-left origin); font sizes
/// are ASS script units on the 288-high canvas of `SubtitleLayout`.
public struct ScreenTextConstants: Sendable, Equatable {
    // MARK: Tracking

    /// A text the recogniser is less sure of than this in every observation
    /// is kept only when it was read again (`lowConfidenceMinimumSightings`).
    public var minimumConfidence = 0.5
    /// Observations less sure than this are dropped. Vision's accurate
    /// recogniser gives only a few values, and they do not follow how right a
    /// reading is: in a Japanese music video it read every name card the same
    /// at 0.3 again and again, and gave 1 to digits it made out of the picture.
    public var lowConfidenceFloor = 0.3
    /// A text under `minimumConfidence` stays when it was read in at least
    /// this many frames, each line on its own: a single unsure reading is
    /// mostly something made out of the picture, a repeated one is text.
    /// Frames the sampler filled in between two readings do not count.
    public var lowConfidenceMinimumSightings = 2
    /// Two lines of one frame are one block when the gap between them is
    /// smaller than this share of the smaller line's height and they overlap
    /// horizontally.
    public var blockLineGapRatio = 0.6
    /// A block continues a track when its text is at least this similar …
    public var linkTextSimilarity = 0.8
    /// … and its box overlaps the track's last box at least this much (IoU).
    public var linkBoxIoU = 0.5
    /// A track survives this many seconds without being seen.
    public var linkMaximumGap = 1.0
    /// Tracks of one text that follow each other within `linkMaximumGap`
    /// are one text when their whole blocks, the last of the one and the
    /// first of the next, overlap at least this much (IoU). Linking compares
    /// only the sure lines of a block, so a name card whose second line
    /// flips between sure and unsure is cut into pieces in one place; this
    /// joins them. Stricter than `linkBoxIoU`: the same text close by is
    /// left as it was.
    public var joinBoxIoU = 0.7

    // MARK: Filtering

    public var minimumDuration = 1.2
    /// Glyph height as a share of the picture height.
    public var minimumGlyphHeight = 0.025
    /// Share of digits, punctuation and symbols from which a text is not words.
    public var nonWordShare = 0.6
    /// Share of the letters that must be in the target language's script.
    public var targetScriptShare = 0.5
    public var speechSimilarity = 0.6
    /// A speech cue counts when it is within this many seconds of the track.
    public var speechWindow = 1.0
    /// Distinct texts following each other at one height that make a band of
    /// burned-in subtitles.
    public var subtitleBandTextCount = 30
    /// How far the vertical centres of one band may be apart.
    public var subtitleBandTolerance = 0.04
    /// Texts of a band may overlap this long and still follow each other.
    public var subtitleBandOverlapSlack = 0.3
    /// A text on screen longer than this (seconds) is no subtitle line.
    public var subtitleBandMaximumDuration = 15.0
    /// Share of the video a watermark is present for.
    public var watermarkPresence = 0.4
    /// How close to an edge the centre of a watermark is.
    public var watermarkEdgeDistance = 0.12
    public var watermarkMaximumGlyphHeight = 0.05
    /// A show's own mark: a text of at most this many words and letters …
    public var brandingMaximumWords = 3
    public var brandingMaximumCharacters = 20
    /// A single letter is no mark.
    public var brandingMinimumCharacters = 2
    /// … seen in the same place at least this many separate times …
    public var brandingMinimumAppearances = 2
    /// … for at least this share of the video, at any size and anywhere.
    public var brandingPresence = 0.25
    /// The mark with up to this many more words, while the mark is away, is
    /// the show's name …
    public var brandingExtraWords = 1
    /// … where the mark stands (the two boxes overlap; edge to edge is not
    /// enough) with letters of about its size (glyph heights within this factor of each other), …
    public var brandingVariantGlyphRatio = 1.5
    /// … or, anywhere, as the title card the mark gives way to: it ends at
    /// most this many seconds before the mark comes back, or starts at most
    /// this long after the mark left.
    public var brandingTitleCardGap = 2.0
    /// The mark has left only when it is gone for at least this long: shorter
    /// breaks between the pieces it is read in (longer than `linkMaximumGap`)
    /// are joined before its leaving and coming back are measured.
    public var brandingAppearanceJoinGap = 3.0
    /// Centre drift, as a share of the picture, from which a text is moving.
    public var movingCentreDrift = 0.05
    /// Height change (largest against smallest) from which a text is moving.
    public var movingHeightChange = 0.3
    /// Height against width (in pixels) from which a text is vertical.
    public var verticalAspectRatio = 2.0
    public var verticalMinimumCharacters = 2

    // MARK: Placement

    public var minimumLabelSize = 9
    public var maximumLabelSize = 20
    public var maximumLabelLines = 2
    /// The label goes to the left first when the box centre is past this.
    public var leftFirstCentre = 0.55
    /// Height of the band kept free for subtitles, on the subtitle side,
    /// across the whole width: used when the subtitles are not known.
    public var subtitleBandHeight = 0.24
    /// When they are, each subtitle line on screen while a label is keeps its
    /// own room: lines as tall as their font size (libass reads a size as
    /// the height of a line), widths estimated as for wrapping, and this
    /// share of the size more room around each.
    public var subtitleLineHeight = 1.0
    public var subtitleClearance = 0.3
    /// Latin glyphs average about this share of an em (as in `SubtitleLayout`);
    /// CJK glyphs are one em wide.
    public var latinGlyphWidth = 0.55
    /// Line height in ems.
    public var labelLineHeight = 1.25
    /// Gap between the source text and its label, in ems.
    public var labelGap = 0.4
    public var maximumSimultaneousLabels = 3
    public var maximumLabelsPerMinute = 8
    /// Labels on screen together must be readable in the time they are
    /// there: their reading load is at most this many units per second.
    /// A CJK, kana or hangul character is one unit (about what a viewer
    /// reads in a twelfth of a second beside a moving picture, while a
    /// subtitle may also be on screen); …
    public var readingUnitsPerSecond = 12.0
    /// … any other letter or digit this share of a unit (a Latin word of six
    /// letters is about two). Punctuation and spaces cost nothing.
    public var latinReadingUnit = 1.0 / 3.0

    // MARK: Burning

    public var labelFadeMilliseconds = 120

    // MARK: Glosses

    public var glossMinimumCueDuration = 1.5
    public var glossMaximumLines = 2
    /// A gloss that does not fit moves to the term's next occurrence within
    /// this many seconds.
    public var glossDeferralWindow = 60.0
    public var maximumGlossesPerVideo = 20
    public var minimumGlossSpacing = 45.0

    public init() {}

    public static let standard = ScreenTextConstants()
}
