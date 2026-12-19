"""Score existing same-language SRT tracks using an explicit, source-pinned cue map.

Unlike reference-metrics, this tool never picks a matching cue by timestamp or
by caption text. The map must be annotated before looking at the timing score.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path
import re
from statistics import median

from .srt import Cue, parse_srt

KIND = "same-language-cue-ids-v1"
_LANGUAGE = re.compile(r"[a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,8}){0,4}\Z")
_ID = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9._:-]{0,119}\Z")
_CLOCK = re.compile(r"^\s*(\d{1,2}):([0-5]\d):([0-5]\d)[,.](\d{3})\s+-->\s+(\d{1,2}):([0-5]\d):([0-5]\d)[,.](\d{3})\s*$")


def _pinned_cues(raw: bytes, expected: object, name: str) -> tuple[dict[int, Cue], dict[int, int]]:
    if not isinstance(expected, str) or hashlib.sha256(raw).hexdigest() != expected:
        raise ValueError(f"{name}: annotation does not pin the exact input bytes")
    text = raw.decode("utf-8-sig")
    lines = text.splitlines()
    clocks = [i for i, line in enumerate(lines) if "-->" in line]
    if any(_CLOCK.fullmatch(lines[i]) is None for i in clocks):
        raise ValueError(f"{name}: only unambiguous millisecond SRT clocks are supported")
    explicit_indices = []
    for i in clocks:
        if i == 0 or re.fullmatch(r"[1-9][0-9]{0,8}", lines[i - 1].strip()) is None:
            raise ValueError(f"{name}: every clock needs an explicit positive SRT index")
        explicit_indices.append(int(lines[i - 1].strip()))
    cues = parse_srt(text)
    keyed = {cue.index: cue for cue in cues}
    if not cues or [cue.index for cue in cues] != explicit_indices or len(keyed) != len(cues):
        raise ValueError(f"{name}: missing cues or duplicate SRT indices")
    if any(cue.index < 1 or not (0 <= cue.start < cue.end) for cue in cues):
        raise ValueError(f"{name}: invalid cue index or window")
    if any(a.start > b.start for a, b in zip(cues, cues[1:])):
        raise ValueError(f"{name}: SRT cues are not in playback order")
    return keyed, {cue.index: position for position, cue in enumerate(cues)}


def _quantiles(values: list[float]) -> dict:
    absolute = sorted(abs(x) for x in values)
    def percentile(p: float) -> float:
        rank = (len(absolute) - 1) * p
        lo, hi = math.floor(rank), math.ceil(rank)
        return absolute[lo] if lo == hi else absolute[lo] * (hi - rank) + absolute[hi] * (rank - lo)
    return {
        "median_abs_ms": round(median(absolute), 3),
        "p90_abs_ms": round(percentile(0.90), 3),
        "p95_abs_ms": round(percentile(0.95), 3),
        "within_ms": {str(t): sum(n <= t for n in absolute) for t in (250, 500, 1000)},
    }


def evaluate(candidate: bytes, reference: bytes, annotation: dict, *, limit_ms: float = 250) -> dict:
    if not isinstance(annotation, dict) or annotation.get("kind") != KIND:
        raise ValueError("Expected an explicit same-language cue ID map")
    language = annotation.get("candidate_language")
    if not isinstance(language, str) or not _LANGUAGE.fullmatch(language) or annotation.get("reference_language") != language:
        raise ValueError("The map must explicitly declare the same language for both exact tracks")
    if not math.isfinite(limit_ms) or limit_ms < 0:
        raise ValueError("The timing tolerance must be finite and nonnegative")
    source, source_order = _pinned_cues(candidate, annotation.get("candidate_sha256"), "candidate")
    gold, gold_order = _pinned_cues(reference, annotation.get("reference_sha256"), "reference")
    anchors = annotation.get("anchors")
    if not isinstance(anchors, list) or not anchors:
        raise ValueError("At least one pre-annotated cue identity is required")

    ids, source_used, gold_used = set(), set(), set()
    matched = []
    for entry in anchors:
        if not isinstance(entry, dict):
            raise ValueError("Invalid annotated anchor")
        label, s, g = (entry.get(key) for key in ("id", "candidate_index", "reference_index"))
        if not isinstance(label, str) or not _ID.fullmatch(label) or label in ids:
            raise ValueError("Missing, invalid, or duplicate identity")
        if type(s) is not int or type(g) is not int or s not in source or g not in gold:
            raise ValueError("An annotated identity points to an absent cue index")
        if s in source_used or g in gold_used:
            raise ValueError("The identity map is not one-to-one")
        ids.add(label)
        source_used.add(s)
        gold_used.add(g)
        matched.append((label, s, g))

    matched.sort(key=lambda row: source_order[row[1]])
    if any(gold_order[a[2]] >= gold_order[b[2]] for a, b in zip(matched, matched[1:])):
        raise ValueError("Annotated identities cross playback order")
    rows = []
    starts, ends = [], []
    for label, s, g in matched:
        actual, expected = source[s], gold[g]
        start = round((actual.start - expected.start) * 1000, 3)
        end = round((actual.end - expected.end) * 1000, 3)
        starts.append(start)
        ends.append(end)
        rows.append({
            "id": label, "candidate_index": s, "reference_index": g,
            "start_error_ms": start, "end_error_ms": end,
            "within_limit": max(abs(start), abs(end)) <= limit_ms,
        })
    return {
        "mode": KIND, "language_declared_by_annotator": language,
        "candidate_cues": len(source), "reference_cues": len(gold),
        "annotated_pairs": len(rows),
        "unannotated_candidate_cues": len(source) - len(rows),
        "unused_reference_cues": len(gold) - len(rows),
        "limit_ms": limit_ms, "anchors": rows,
        "start": _quantiles(starts), "end": _quantiles(ends),
        "all_anchors_within_limit": all(row["within_limit"] for row in rows),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--anchor-map", type=Path, required=True)
    parser.add_argument("--limit-ms", type=float, default=250)
    parser.add_argument("--allow-partial-candidate", action="store_true",
                        help="Score only explicitly annotated candidate cues; coverage remains in the report.")
    parser.add_argument("--require-complete-reference", action="store_true",
                        help="Also fail if the reference file has unused cues outside the annotations.")
    args = parser.parse_args()
    try:
        report = evaluate(args.candidate.read_bytes(), args.reference.read_bytes(),
                          json.loads(args.anchor_map.read_text(encoding="utf-8")), limit_ms=args.limit_ms)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(json.dumps(report, indent=2, allow_nan=False))
    return int(
        not report["all_anchors_within_limit"]
        or (not args.allow_partial_candidate and report["unannotated_candidate_cues"] != 0)
        or (args.require_complete_reference and report["unused_reference_cues"] != 0)
    )


if __name__ == "__main__":
    raise SystemExit(main())
