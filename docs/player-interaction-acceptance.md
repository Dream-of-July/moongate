# Player interaction acceptance

Scope: Mac and iPhone normal player. Open or link one issue per independently reproducible defect. A ticket records the starting view, expected result, observed result, platform/build, and evidence before it earns a fix PR. An independent reviewer uses the same entry point and separately tries a counterexample. Keep failing or unrun coverage visible.

| Area | Minimum checks | Evidence |
| --- | --- | --- |
| Mac play affordances (#25) | Inspect library/Continue Watching, the paused player centre and transport separately. Move pointer in/out, pause/play, then repeat in fullscreen. One visual primary play action per surface; a decorative marker must not look like a second action. Keyboard and VoiceOver still work. | Actual Mac walkthrough and before/after capture. |
| Mac fullscreen and controls (#16) | First and repeated entry/exit; double-click video; native window control remains available; idle hides controls and materials with no glass residue; movement wakes them. Menus, scrubbing and focus retain usable controls. | Native Mac recording including idle, hover, and system fullscreen UI. |
| iPhone controls and movement (#15) | Portrait and landscape, interrupted transition and rapid repeated toggles. During collapse the backing and its controls move and fade together; a frozen caption remains anchored. Recheck with Reduce Motion and long wrapped text. | Original-frame Simulator recording, plus device checks for system behavior. |
| iPhone volume | Hardware buttons in visible, hidden and transitioning states, while playing and paused. Verify one audible change and no double indicator; don't infer from Simulator or overlay mocks. | Physical iPhone and native HUD. |
| iPhone transcript (#18, #27) | Short and long bilingual content at 1× and 2×, pause/seek during movement, rotation and accessibility focus. Evaluate proposed full-page gesture separately from scrolling and system dismissal; any return moves the transcript, not playback. | Native visual traces with real frame timestamps; report untested proposed behavior separately. |
| iPhone AI summary (#14, #19) | Open from the three-dot menu with and without a saved summary. Check clear empty/offline/failure state, repeat taps and wrong item prevention. Test paired generation separately from the unpaired empty state. | Normal app walkthrough and scoped local fixture result. |

## Evidence and status

- Record build/ref, platform/device, input and actual result. Label: **source reviewed**, **Simulator passed**, **native/physical passed**, **failed**, or **not run**. No compile-only pass for a visual or hardware claim.
- Use synthetic or public footage in public evidence. Keep personal libraries, signed development packages, logs with secrets, and unreleased private data out of the repository.
- Reopen observed defects after independent red/green verification fails; avoid merging unfinished fixes merely to show activity. Store listing, pricing and release approvals are separate.
