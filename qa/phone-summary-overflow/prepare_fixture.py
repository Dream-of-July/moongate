"""Add a synthetic summary to an offline scratch fixture, never a running device."""

import base64
import hashlib
import json
from pathlib import Path
import sys


def compact(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=True, separators=(",", ":")).encode()


def prepare(state):
    if state != state.resolve(strict=True) or state.parent != Path("/private/tmp") or not state.name.startswith("moongate-ios-kept."):
        raise ValueError("Only a canonical /private/tmp/moongate-ios-kept.* directory is allowed")
    record, clip = state / "download.json", state / "fixture.mp4"
    for path in (record, clip):
        if path.is_symlink() or not path.is_file():
            raise ValueError("Run the repository's synthetic kept generator first")
    document = json.loads(record.read_bytes())
    item = document["item"]
    if (item["id"], item["title"], item["addedAt"], document["fileName"]) != (
        "moongate-ci-local-clip", "Moongate CI Local Clip", 1735689600, "fixture.mp4"
    ) or not (0 < clip.stat().st_size == document["file"]["size"] < 10_000_000) or "subtitles" in document:
        raise ValueError("Only the unmodified base QA fixture is accepted")

    cue = {"start": 0, "end": 36, "original": "Synthetic archive sentence."}
    revision = base64.b64encode(hashlib.sha256(compact([cue])).digest()).decode()
    # PhoneMinutes.path uses Foundation's default Date epoch and a digest
    # of the exact ordered caption strings.
    cache_key = hashlib.sha256(item["id"].encode() + compact(item["addedAt"] - 978307200) + revision.encode()).hexdigest()
    document["subtitles"] = {"originalLanguage": "en", "cues": [cue]}
    document["localTranscript"] = True
    item["subtitleTracks"] = [{"originalLanguage": "en"}]
    cue_reference = {"index": 0, "start": 0, "end": 36}
    summary = {
        "cueCount": 1, "overview": "B4 neutral archive overview", "relations": [], "sourceRevision": revision,
        "chapters": [{"title": "B4 neutral archive chapter", "lead": "One synthetic local example.",
                      "seconds": 0, "jpeg": "", "frameSeconds": 0, "evidence": cue_reference,
                      "paragraphs": [
                          {"kind": "explanation", "text": "Archived prose.", "seconds": 0, "evidence": cue_reference},
                          {"kind": "example", "text": "An unbound archival clock.", "seconds": 123},
                      ], "relations": []}],
    }
    archives = state / "summary-cache"
    archives.mkdir(mode=0o700)
    with (archives / (cache_key + ".json")).open("xb") as output:
        output.write(compact(summary))
    temporary = state / ".summary-fixture-manifest"
    with temporary.open("xb") as output:
        output.write(compact(document))
    temporary.replace(record)
    return revision, cache_key


if __name__ == "__main__":
    try:
        if len(sys.argv) != 2:
            raise ValueError("Pass one scratch directory")
        print(*prepare(Path(sys.argv[1])))
    except (OSError, ValueError, TypeError, KeyError) as error:
        raise SystemExit(f"Neutral saved-summary fixture was not staged: {error}") from error
