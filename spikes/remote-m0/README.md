# M0 trial: iPhone ↔ Mac over iroh

Throwaway trial for the iPhone companion (design: `docs/exec-plans/2026-12-14-iphone-companion-research.md`). Not part of the Moongate app.

- `Sources/M0Kit`: shared wire format and client (one request per QUIC bidirectional stream).
- `Sources/m0-host`: Mac host. `serve <folder>` serves the videos in a folder; `probe <pairing link>` is a self-test (`M0_RELAY_ONLY=1` starts on the relay).
- `App/`: iPhone app (pair by QR, live route, speed test, player through a loopback HTTP bridge, report back to the Mac).

Run:

```bash
zsh spikes/remote-m0/run-host.sh
```

```bash
zsh spikes/remote-m0/run-on-phone.sh
```

Both scripts build from a copy in `~/Library/Caches/m0-src`: building inside `~/Documents` stalls because iCloud sync holds file locks on the project.

Host state lives in `~/Library/Application Support/MoongateM0/` (key and token as 0600 files, `pairing-qr.png`, `host.log`, `reports.log`).
