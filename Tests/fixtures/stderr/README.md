# yt-dlp stderr fixtures

These files feed `FailureClassifierTests`. Each one is the stderr of a failed
yt-dlp run for one failure category: sign-in, risk control, DRM, missing
script runtime, outdated downloader, format unavailable, 403, network, disk
full, write permission, unsupported link and an ordinary error.

**They are reconstructed, not captured.** Each was written by hand from the
message texts yt-dlp prints for that situation (the `ERROR:` / `WARNING:`
wording in yt-dlp's extractors, downloader and `YoutubeDL.py`), arranged the
way a real run prints them. No file came from a real run on anyone's machine.

They contain no real tokens, cookies, account names or signed media URLs.
Video IDs are public sample IDs or made up, local paths are generic, and every
URL is a plain page URL without a query that could carry a signature.

When a real sample is added later, run it through `DiagnosticRedactor` first
and check the result by eye before committing it.

The expected classification and context (link, saved sign-in, deno, stage)
for each file live in the test's table, not in the files, so the files stay
plain stderr.
