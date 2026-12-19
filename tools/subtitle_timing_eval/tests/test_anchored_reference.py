from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

from subtitle_timing_eval.anchored_reference import KIND, evaluate, main
from subtitle_timing_eval.metrics import evaluate_cues_against_reference_cues, summarize_report
from subtitle_timing_eval.srt import Cue, format_time, parse_srt


def text(entries: list[Cue]) -> bytes:
    return "".join(f"{entry.index}\n{format_time(entry.start)} --> {format_time(entry.end)}\n{entry.text}\n\n"
                   for entry in entries).encode("utf-8")


def mapping(a: bytes, b: bytes, items: list[tuple[str, int, int]]) -> dict:
    return {
        "kind": KIND, "candidate_language": "en", "reference_language": "en",
        "candidate_sha256": hashlib.sha256(a).hexdigest(), "reference_sha256": hashlib.sha256(b).hexdigest(),
        "anchors": [
            {"id": identity, "candidate_index": candidate, "reference_index": reference}
            for identity, candidate, reference in items
        ],
    }


class AnchoredReferenceTests(unittest.TestCase):
    def test_same_language_known_next_utterance_false_pass_becomes_two_second_error(self):
        lines = ["Bring the orange tray.", "The visitor said no.", "He left without her.", "That closes this round."]
        reference = text([Cue(i + 1, i * 2, i * 2 + 0.8, line) for i, line in enumerate(lines)])
        shifted = text([Cue(i + 1, i * 2 + 2, i * 2 + 2.8, line) for i, line in enumerate(lines[:3])])
        old = summarize_report(evaluate_cues_against_reference_cues(
            parse_srt(shifted.decode()), parse_srt(reference.decode()), "known_shift"
        ))
        self.assertEqual(old["accepted_ratio"], 1)
        self.assertEqual(old["p90_abs_start_error_ms"], 0)
        annotations = [("opening", 1, 1), ("reply", 2, 2), ("exit", 3, 3)]
        exact = evaluate(shifted, reference, mapping(shifted, reference, annotations))
        self.assertEqual(exact["start"]["p95_abs_ms"], 2000)
        self.assertEqual(exact["end"]["p95_abs_ms"], 2000)
        self.assertEqual([row["start_error_ms"] for row in exact["anchors"]], [2000] * 3)
        self.assertFalse(exact["all_anchors_within_limit"])
        self.assertEqual(exact["unannotated_candidate_cues"], 0)
        self.assertEqual(exact["unused_reference_cues"], 1)

    def test_repeated_spoken_text_does_not_create_or_replace_explicit_identities(self):
        cue_a = text([Cue(10, 2, 2.7, "Yes."), Cue(22, 4, 4.7, "Yes.")])
        cue_b = text([Cue(1, 2, 2.7, "Yes."), Cue(2, 4, 4.7, "Yes.")])
        identities = [("later", 22, 2), ("earlier", 10, 1)]
        report = evaluate(cue_a, cue_b, mapping(cue_a, cue_b, identities))
        self.assertTrue(report["all_anchors_within_limit"])
        self.assertEqual([row["id"] for row in report["anchors"]], ["earlier", "later"])
        partial = evaluate(cue_a, cue_b, mapping(cue_a, cue_b, identities[:1]))
        self.assertEqual(partial["annotated_pairs"], 1)
        self.assertEqual(partial["unannotated_candidate_cues"], 1)

    def test_declining_stale_ambiguous_missing_or_unordered_annotations(self):
        a = text([Cue(1, 1, 1.7, "Yes."), Cue(2, 3, 3.7, "No.")])
        b = text([Cue(1, 1, 1.7, "Yes."), Cue(2, 3, 3.7, "No.")])
        one = mapping(a, b, [("a", 1, 1)])
        for entries in (
            [("a", 1, 1), ("a", 2, 2)],
            [("a", 1, 1), ("b", 2, 1)],
            [("a", 1, 1), ("b", 1, 2)],
            [("a", 1, 2), ("b", 2, 1)],
            [("a", 3, 1)],
            [("a", True, 1)],
            [],
        ):
            with self.subTest(entries=entries), self.assertRaises(ValueError):
                evaluate(a, b, mapping(a, b, entries))
        with self.assertRaises(ValueError):
            evaluate(a.replace(b"Yes.", b"Maybe."), b, one)
        ambiguous = text([Cue(1, 1, 1.7, "Yes."), Cue(1, 3, 3.7, "No.")])
        with self.assertRaises(ValueError):
            evaluate(ambiguous, b, mapping(ambiguous, b, [("a", 1, 1)]))
        invalid_time = a.replace(b"00:00:01,000", b"00:00:60,000")
        with self.assertRaises(ValueError):
            evaluate(invalid_time, b, mapping(invalid_time, b, [("a", 1, 1)]))

    def test_cli_requires_candidate_coverage_unless_explicitly_scoped(self):
        track = text([Cue(1, 1, 1.6, "Yes."), Cue(2, 3, 3.6, "No.")])
        anchor = mapping(track, track, [("a", 1, 1)])
        args = ["anchored_reference", "--candidate", "c.srt", "--reference", "r.srt",
                "--anchor-map", "anchor.json"]
        for flags, expected in [
            ([], 1),
            (["--allow-partial-candidate"], 0),
            (["--allow-partial-candidate", "--require-complete-reference"], 1),
        ]:
            output = io.StringIO()
            with self.subTest(flags=flags), patch.object(sys, "argv", args + flags), \
                 patch.object(Path, "read_bytes", return_value=track), \
                 patch.object(Path, "read_text", return_value=json.dumps(anchor)), redirect_stdout(output):
                self.assertEqual(main(), expected)
            self.assertEqual(json.loads(output.getvalue())["unannotated_candidate_cues"], 1)

    def test_cross_language_legacy_mode_behaves_as_before_not_an_identity_claim(self):
        en = text([Cue(1, 2, 2.8, "She didn't see him.")])
        zh = text([Cue(1, 2, 2.8, "她没有见到他。")])
        declared = mapping(zh, en, [("a", 1, 1)])
        declared["candidate_language"] = "zh"
        with self.assertRaises(ValueError):
            evaluate(zh, en, declared)
        legacy = evaluate_cues_against_reference_cues(parse_srt(zh.decode()), parse_srt(en.decode()), "translated_clock")
        self.assertEqual(legacy["alignment_mode"], "reference_cue")
        self.assertEqual(summarize_report(legacy)["accepted_ratio"], 1)
