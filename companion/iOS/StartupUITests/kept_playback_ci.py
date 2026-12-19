"""Only the dedicated, freshly created CI simulator may hold this synthetic fixture."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sys
import uuid

BUNDLE = "MoongateCompanion.app"
EXECUTABLE = "MoongateCompanion"
CLIP = "moongate-ci-local-clip"
FILES = ("fixture.mp4", "download.json")
NAME = re.compile(r"Moongate-Kept-[0-9]+-[0-9]+-[0-9A-Fa-f-]{36}")
UUID = re.compile(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")


def require(condition, why):
    if not condition:
        raise SystemExit(why)


def path_kind(path, directory):
    return (not path.is_symlink() and (path.is_dir() if directory else path.is_file())
            and path.resolve(strict=True) == path)


def device_rows(document):
    for runtime, rows in document["devices"].items():
        for row in rows:
            yield runtime, row


def owned_device(state, cleanup):
    before = {d["udid"].upper() for _, d in device_rows(json.loads((state / "before.json").read_text()))}
    runtime, name = (state / "device-intent").read_text().splitlines()
    require(re.fullmatch(NAME, name) and runtime.startswith("com.apple.CoreSimulator.SimRuntime.iOS-"),
            "The disposable simulator intent is invalid.")
    rows = list(device_rows(json.load(sys.stdin)))
    candidates = [d for r, d in rows
                  if r == runtime and d["name"] == name and d["udid"].upper() not in before]
    require(len(candidates) <= 1, "More than one newly created simulator matched our exact intent.")
    receipt = state / "owned-simulator"
    value = receipt.read_text().strip() if path_kind(receipt, False) else ""
    if not candidates:
        require(cleanup and not any(d["udid"].upper() == value.upper() for _, d in rows),
                "The recorded simulator is not the new owned destination.")
        return
    candidate = candidates[0]["udid"]
    require(re.fullmatch(UUID, candidate), "The matched simulator has a malformed identifier.")
    if re.fullmatch(UUID, value):
        require(value.upper() == candidate.upper(), "Create receipt and simulator intent disagree.")
    else:
        require(cleanup, "A valid simulator create receipt is required before staging.")
        # Cleanup may recover a create interrupted before it printed its UUID.
        # The name has an independent UUID and this row did not exist before creation.
    print(candidate)


def app_container(home, sim, raw, kind):
    require(re.fullmatch(UUID, sim), "Not an owned simulator UUID.")
    base = home / "Library/Developer/CoreSimulator/Devices" / sim / "data/Containers"
    path = Path(raw)
    require(path.is_absolute() and path_kind(path, True), "Simulator container is not a real canonical directory.")
    parent = path.parent if kind == "data" else path.parent.parent
    component = path.name if kind == "data" else path.parent.name
    expected = base / ("Data/Application" if kind == "data" else "Bundle/Application")
    require(path_kind(expected, True) and parent == expected and re.fullmatch(UUID, component),
            "Simulator returned a container outside this exact fresh device.")
    if kind == "app":
        require(path.name == BUNDLE, "The installed App package has the wrong name.")
    return path


def digest(path):
    require(path_kind(path, False), "An expected fixture or binary is missing or is not a regular file.")
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def fixture(mode, state, sim, raw_data, raw_app, raw_product, raw_home):
    home = Path(raw_home).resolve(strict=True)
    data = app_container(home, sim, raw_data, "data")
    app = app_container(home, sim, raw_app, "app")
    product = Path(raw_product).resolve(strict=True)
    require(product.name == BUNDLE and digest(app / EXECUTABLE) == digest(product / EXECUTABLE),
            "The simulator App executable is not the exact normal build.")
    parent = data
    for name in ("Library", "Application Support", "Downloads"):
        parent /= name
        if mode == "seed" and not parent.exists() and not parent.is_symlink():
            parent.mkdir(mode=0o700)
        require(path_kind(parent, True), "A Downloads storage ancestor is missing or not a real directory.")
    target = parent / CLIP
    if mode == "seed":
        require(not any(parent.iterdir()), "The new app Downloads directory was not empty.")
        staging = parent / (".ci-staging-" + str(uuid.uuid4()))
        staging.mkdir(mode=0o700)
        for name in FILES:
            source = state / name
            require(path_kind(source, False), "Synthetic fixture preparation did not finish.")
            shutil.copyfile(source, staging / name, follow_symlinks=False)
        require(not target.exists() and not target.is_symlink(), "The synthetic kept ID already exists.")
        staging.rename(target)  # App not started; one owner, no existing target.
    require(path_kind(target, True) and {child.name for child in target.iterdir()} == set(FILES),
            "Xcode did not retain exactly the prepared kept record and movie.")
    for name in FILES:
        require(digest(target / name) == digest(state / name), "A prepared fixture changed across XCUI installation.")


def main():
    mode, raw_state, *args = sys.argv[1:]
    state = Path(raw_state)
    require(state.name.startswith("moongate-ios-kept.") and path_kind(state, True),
            "No valid owned run scratch directory.")
    if mode in ("identify", "cleanup"):
        require(not args, "Unexpected simulator custody arguments.")
        if mode == "cleanup" and not (state / "device-intent").exists():
            return  # Failure before any create.
        require(all(path_kind(state / f, False) for f in ("before.json", "device-intent")),
                "No intact simulator ownership inventory.")
        owned_device(state, cleanup=(mode == "cleanup"))
    elif mode in ("seed", "verify"):
        owner = state / "owned-simulator"
        require(len(args) == 5 and path_kind(owner, False)
                and args[0].upper() == owner.read_text().strip().upper(),
                "Fixture operation did not refer to the exact owned simulator.")
        fixture(mode, state, *args)
    else:
        raise SystemExit("Unknown isolated playback admission step.")


if __name__ == "__main__":
    main()
