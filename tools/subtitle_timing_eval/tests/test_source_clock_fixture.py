import shutil
import unittest

from subtitle_timing_eval.source_clock_fixture import fixture, score, verified_oracle


class MarkerClockScoreTests(unittest.TestCase):
    def test_anchor_identity_is_not_inferred_by_nearest_time(self):
        measured = ((1200, 1280), (1700, 1780), (2200, 2280))
        reference = ((1000, 1080), (1500, 1580), (2000, 2080))
        report = score(measured, reference)
        self.assertEqual(report["markers"], 3)
        self.assertEqual(report["start"]["signed_ms"], [200, 200, 200])
        self.assertEqual(report["start"]["p90_abs_ms"], 200)
        self.assertEqual(report["end"]["p95_abs_ms"], 200)
        self.assertEqual(report["start"]["within_ms"]["250"], 3)
        self.assertFalse(report["passes_exact_clock"])

    def test_incomplete_and_invalid_markers_fail_instead_of_reporting_zero_error(self):
        for observed, reference in [
            ((), ()),
            (((0, 80),), ((0, 80), (100, 180))),
            (((float("nan"), 80),), ((0, 80),)),
            (((90, 80),), ((0, 80),)),
            (((0, 80), (75, 150)), ((0, 80), (100, 180))),
        ]:
            with self.subTest(observed=observed, reference=reference):
                with self.assertRaises(ValueError):
                    score(observed, reference)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "requires FFmpeg and FFprobe")
class SourceClockFixtureTests(unittest.TestCase):
    def test_stereo_source_choice_real_pts_offsets_and_midtrack_gap(self):
        report = fixture()
        self.assertTrue(verified_oracle(report))
        cases = report["cases"]
        self.assertEqual(cases["zero-relative-pts"]["stock_first"]["start"]["signed_ms"], [0, 0, 0])
        self.assertEqual(cases["positive-relative-pts"]["stock_first"]["start"]["signed_ms"], [-200] * 3)
        rebased = cases["nonzero-container-origin-and-audio-gap"]
        self.assertEqual(rebased["stock_first"]["start"]["signed_ms"], [-200, -600, -600])
        self.assertEqual(rebased["explicit_second_without_clock_control"]["start"]["signed_ms"], [-650] * 3)
        self.assertEqual(rebased["probe"]["format"]["start_time"], "5.000000")
        self.assertEqual(rebased["probe"]["streams"][2]["disposition"]["default"], 1)
        self.assertFalse(rebased["stock_first_as_if_second_were_selected"]["passes_exact_clock"])
        self.assertTrue(rebased["first_with_clock_control"]["passes_exact_clock"])
        self.assertTrue(rebased["second_with_clock_control"]["passes_exact_clock"])
