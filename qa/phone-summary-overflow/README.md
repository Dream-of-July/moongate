# iPhone: saved AI summary in More (#14)

Use the ordinary App target plus the stock Startup XCTests on an owned,
fresh disposable Simulator with no Apple Account, Mac pairing or API
credentials. Use the existing inventory + custody helper
(`companion/iOS/StartupUITests/kept_playback_ci.py`). Verify the exact app
and XCTest build revision and never reuse a personal Simulator or copy private
videos, archives, preferences, keys or screenshots.

Generate neutral color bars and known kept metadata with
`xcrun swift companion/iOS/StartupUITests/MakeKeptPlaybackFixture.swift "$state"`
in a canonical `/private/tmp/moongate-ios-kept.XXXXXXXX` run directory.

- For `testKeptClipPortraitMoreShowsSummaryWithoutOfferingGeneration` and
  `testKeptClipInfoKeepsSummaryOnlyInItsMoreMenu`, use the unchanged fixture.
  No archive may be present. Expect no primary action, exactly one native More
  row and the empty reader without a Generate button.
- For `testKeptClipPortraitMoreReadsSavedSummary`, run
  `python3 -B qa/phone-summary-overflow/prepare_fixture.py "$state"` before
  seeding the regular two kept files. Additionally stage only the one synthetic
  JSON from `"$state/summary-cache"` into `Library/Caches/Minutes` in the
  verified fresh App data container **before launch**. Require that final
  directory to be absent, create it exclusively and compare the resulting hash
  to the scratch file. Verify both installed app and data paths are canonical
  descendants of the exact owned Simulator UUID. Never add a fixture to a
  running app or in either empty case. The reader must display the actual
  staged existing archive and chapter and label it reference-only. The fixture
  intentionally carries a matching subtitle revision, a valid cue citation and
  an archival clock; the stock reader must not display those as current-video
  evidence, enable seeks, offer a current-attribution label or expose export.
  This is not a paired Mac round trip.
- Set `MOONGATE_NATIVE_SUMMARY_OVERFLOW_QA=1` in the isolated XCTest runner
  plan only after matching fixture/custody. Run only the selected case under
  `MoongateStartupUITests/StartupSmokeTests` with `test-without-building`
  and explicit Simulator UUID; a skip is not a pass. Screenshots are of this
  synthetic stock interface only.

The portrait tests pause the kept sample using its central Pause action and
verify Play is offered before opening More. The initial recorded popover was
correct but the short playback ended during XCTest's idle wait and dismissed
it before the row query. This precondition does not replace the exact-one
menu row, reader title, or archive/empty-state checks.

The tests never request generation. Native drawer motion and hide/wake are #15,
not dependencies of these summary entry checks.
