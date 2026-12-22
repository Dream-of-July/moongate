# External first-pair feedback (#80)

FeedbackFixture.swift takes only preclassified failure sentences. An independent
Swift check can compile it with
`companion/iOS/MoongateCompanion/Model/ExternalFirstPairingFeedback.swift`.
It uses no invitation URL, clipboard, camera, credentials, connection or AppModel.
This is not an iPhone or VoiceOver test.

For later native acceptance, inject already-classified test input in an
isolated environment. Do not use a real invitation or network:

- Show Welcome at default and large Dynamic Type. The note must stay pinned on
  the foreground sheet, not mount below an offscreen scroll position. Close the
  notice, then skip Welcome; the tabs must not repeat it.
- If Welcome closes without acknowledgment, display the same outstanding notice
  on the ordinary tab host, with no second focus request or background action.
  A newer failure must survive a stale previous close. Test Home, Library and
  Search without tab changes or lost keyboard focus unrelated to VoiceOver.
- For invalid/expired and connection failure, read the existing diagnosis and
  recovery. After explicit close, neither foregrounding nor a view redraw should
  reproduce it. A deliberate new attempt can show a fresh notice once.
- From a visible outside failure, open Settings → Connect Mac without scanning or
  pasting. The old notice is neither an inline error nor an overlay. Back should
  restore the same outstanding notice in the ordinary tabs (or Welcome if
  still visible), without requesting VoiceOver focus again if already requested.
  If a deliberate new attempt fails while Connect Mac is visible, only its
  existing inline error should appear; it should not replay on Back. Manual
  Scan/Paste and #58's progress do not change, and an already-paired phone still
  asks before replacing the Mac.
- With VoiceOver, verify the combined diagnosis and guidance, the dismiss action,
  and actual focus transfer/return. Source ownership is not proof of focus.
