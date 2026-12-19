"""Offline source-clock fixture for the subtitle timing evaluator.

Known PCM markers, not speech recognition. No downloads, device, model, or
input files: a tiny video and two stereo audio tracks are generated in memory.
"""
from __future__ import annotations

import argparse
from array import array
from dataclasses import dataclass
import io
import json
import math
from statistics import median
import subprocess
import sys
import wave


# Mirrors ASRAudioExtractionPlan's filter/output options, substituting pipes
# for the two file paths. FFmpeg's default audio disposition is NOT consulted.
STOCK_OPTIONS = (
    "-map", "0:a:0", "-vn", "-ac", "1", "-ar", "16000",
    "-c:a", "pcm_s16le", "-f", "wav",
)
RATE = 16000
MARKERS = ((320, 1140, 2460), (550, 1360, 2110))
PULSE_MS = 80
TOLERANCE_MS = 2.0


@dataclass(frozen=True)
class Scenario:
    name: str
    video_start_ms: int
    audio_leads_ms: tuple[int, int]
    gap_a_ms: int = 0


SCENARIOS = (
    Scenario("zero-relative-pts", 0, (0, 650)),
    Scenario("positive-relative-pts", 0, (200, 650)),
    Scenario("nonzero-container-origin-and-audio-gap", 5000, (200, 650), 400),
)


def _tool(args: list[str], data: bytes | None = None) -> bytes:
    result = subprocess.run(args, input=data, capture_output=True, timeout=15, check=False)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout


def _timestamp(ms: int) -> str:
    return f"{ms / 1000:.3f}"


def _build(scenario: Scenario, ffmpeg: str) -> bytes:
    args = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
            "-itsoffset", _timestamp(scenario.video_start_ms), "-f", "lavfi",
            "-i", "color=c=black:s=32x32:r=25:d=5"]
    for track, markers in enumerate(MARKERS):
        pulses = "+".join(
            f"between(t\\,{_timestamp(start)}\\,{_timestamp(start+PULSE_MS)})"
            for start in markers
        )
        pulse = f"0.8*({pulses})"
        # Track A has sound on the left only; the default track B, on the right only.
        channels = f"{pulse}|0" if track == 0 else f"0|{pulse}"
        signal = f"aevalsrc={channels}:s=48000:d=3"
        if track == 0 and scenario.gap_a_ms:
            signal += f",asetpts=PTS+{_timestamp(scenario.gap_a_ms)}/TB*gte(T\\,1.000)"
        args += ["-itsoffset", _timestamp(scenario.video_start_ms + scenario.audio_leads_ms[track]),
                 "-f", "lavfi", "-i", signal]
    args += ["-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
             "-c:v", "ffv1", "-c:a", "pcm_s16le",
             "-disposition:a:0", "0", "-disposition:a:1", "default", "-f", "matroska", "pipe:1"]
    return _tool(args)


def _verify_container(media: bytes, scenario: Scenario, ffprobe: str) -> dict:
    streams = json.loads(_tool([ffprobe, "-v", "error", "-show_entries",
        "format=start_time:stream=index,codec_type,channels,start_time,sample_rate:stream_disposition=default",
        "-of", "json", "pipe:0"], media))
    video, a, b = streams["streams"]
    origin = round(float(streams["format"]["start_time"]) * 1000)
    video_start = round(float(video["start_time"]) * 1000)
    if video["codec_type"] != "video" or origin != video_start or origin != scenario.video_start_ms:
        raise ValueError("Unexpected video/container start")
    for index, stream in enumerate((a, b)):
        actual = round(float(stream["start_time"]) * 1000) - origin
        if (stream["codec_type"] != "audio" or stream["index"] != index + 1
            or stream["channels"] != 2 or stream["sample_rate"] != "48000"
            or stream["disposition"]["default"] != index or actual != scenario.audio_leads_ms[index]):
            raise ValueError(f"Unexpected physical audio stream {index}: {stream}")
    return streams


def _extract(media: bytes, ffmpeg: str, track: int, *, clock_control: bool) -> tuple[tuple[float, float], ...]:
    options = list(STOCK_OPTIONS)
    options[1] = f"0:a:{track}"
    if clock_control:
        # Fixture-only comparison. Production cannot assume that every input
        # has this origin, that a gap is bounded, or this is the played track.
        options[3:3] = ["-af", "aresample=async=1:first_pts=0"]
    wav = _tool([ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
                 "-y", "-i", "pipe:0", *options, "pipe:1"], media)
    with wave.open(io.BytesIO(wav)) as f:
        if (f.getnchannels(), f.getframerate(), f.getsampwidth()) != (1, RATE, 2):
            raise ValueError("Expected 16 kHz 16-bit mono PCM")
        samples = array("h", f.readframes(f.getnframes()))
    if sys.byteorder == "big":
        samples.byteswap()
    if not samples or max(samples) < 4000:
        raise ValueError("Expected the chosen source channel to survive the downmix")
    edges: list[list[int]] = []
    for index, value in enumerate(samples):
        if abs(value) <= 1500:
            continue
        if not edges or index - edges[-1][1] > RATE // 80:
            edges.append([index, index])
        else:
            edges[-1][1] = index
    return tuple((start * 1000 / RATE, (end + 1) * 1000 / RATE) for start, end in edges)


def _reference(scenario: Scenario, track: int) -> tuple[tuple[int, int], ...]:
    return tuple((start + lead, start + lead + PULSE_MS) for start, lead in (
        (start, scenario.audio_leads_ms[track] + (scenario.gap_a_ms if track == 0 and start >= 1000 else 0))
        for start in MARKERS[track]
    ))


def _distribution(errors: list[float]) -> dict:
    values = sorted(abs(error) for error in errors)
    def percentile(p: float) -> float:
        rank = (len(values) - 1) * p
        lo, hi = math.floor(rank), math.ceil(rank)
        return values[lo] if lo == hi else values[lo] * (hi - rank) + values[hi] * (rank - lo)
    return {
        "signed_ms": [round(error, 3) for error in errors],
        "median_abs_ms": round(median(values), 3),
        "p90_abs_ms": round(percentile(0.90), 3),
        "p95_abs_ms": round(percentile(0.95), 3),
        "within_ms": {str(t): sum(value <= t for value in values) for t in (2, 250, 500, 1000)},
    }


def score(observed: tuple, reference: tuple) -> dict:
    # Marker order/number is known at construction. Nearest-time matching could
    # hide the wrong track or an offset by accidentally choosing the next hit.
    if not reference or len(observed) != len(reference):
        raise ValueError(f"Marker identity/count mismatch: measured {len(observed)}, expected {len(reference)}")
    for windows in (observed, reference):
        if any(not math.isfinite(s) or not math.isfinite(e) or s < 0 or s >= e for s, e in windows):
            raise ValueError("Invalid marker windows")
        if any(a[1] > b[0] for a, b in zip(windows, windows[1:])):
            raise ValueError("Marker windows must be ordered and disjoint")
    starts = [a - b for (a, _), (b, _) in zip(observed, reference)]
    ends = [a - b for (_, a), (_, b) in zip(observed, reference)]
    return {
        "markers": len(reference), "observed_ms": observed, "reference_ms": reference,
        "start": _distribution(starts), "end": _distribution(ends),
        "passes_exact_clock": all(abs(error) <= TOLERANCE_MS for error in starts + ends),
    }


def fixture(ffmpeg: str = "ffmpeg", ffprobe: str = "ffprobe") -> dict:
    cases = {}
    for scenario in SCENARIOS:
        media = _build(scenario, ffmpeg)
        metadata = _verify_container(media, scenario, ffprobe)
        a, b = (_reference(scenario, i) for i in range(2))
        stock = _extract(media, ffmpeg, 0, clock_control=False)
        cases[scenario.name] = {
            "probe": metadata,
            "stock_first": score(stock, a),
            "stock_first_as_if_second_were_selected": score(stock, b),
            "explicit_second_without_clock_control": score(_extract(media, ffmpeg, 1, clock_control=False), b),
            "first_with_clock_control": score(_extract(media, ffmpeg, 0, clock_control=True), a),
            "second_with_clock_control": score(_extract(media, ffmpeg, 1, clock_control=True), b),
        }
    return {
        "scope": "synthetic PCM markers; no ASR, speech, native playback, or automatic track selection claim",
        "tolerance_ms": TOLERANCE_MS,
        "cases": cases,
    }


def verified_oracle(report: dict) -> bool:
    cases = report["cases"]
    stock = [c["stock_first"]["passes_exact_clock"] for c in cases.values()]
    return stock == [True, False, False] and all(
        c["first_with_clock_control"]["passes_exact_clock"]
        and c["second_with_clock_control"]["passes_exact_clock"]
        and not c["explicit_second_without_clock_control"]["passes_exact_clock"]
        and not c["stock_first_as_if_second_were_selected"]["passes_exact_clock"]
        for c in cases.values()
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--ffprobe", default="ffprobe")
    parser.add_argument("--require-stock-clock", action="store_true",
                        help="Exit nonzero while the production extraction profile fails a measured source clock.")
    args = parser.parse_args()
    report = fixture(args.ffmpeg, args.ffprobe)
    report["expected_fixture_controls_verified"] = verified_oracle(report)
    report["stock_clock_pass"] = all(c["stock_first"]["passes_exact_clock"] for c in report["cases"].values())
    print(json.dumps(report, indent=2, allow_nan=False))
    return int(not report["expected_fixture_controls_verified"] or (args.require_stock_clock and not report["stock_clock_pass"]))


if __name__ == "__main__":
    raise SystemExit(main())
