# Lessons

## Ad-hoc signed apps and macOS permissions (2026-12-09)

- An ad-hoc signed app's TCC grant (Accessibility, Microphone) is pinned to that exact build. Each rebuild is a new
  app to macOS; the old entry in System Settings still shows "on" but no longer applies, and `AXIsProcessTrusted()`
  stays false. Fix: `tccutil reset Accessibility <bundle id>`, relaunch, grant again.
- Starting an app's binary from a terminal credits permissions to the terminal, so a test that way can pass while
  the real app (opened with `open`) fails. Test the app the way the user launches it: `open --stdout/--stderr <log>`.
- Never let a failure lose the user's data silently: if the paste can't happen, leave the text on the clipboard and log why.

## Self-tests that paste (2026-12-09)

- A dictation self-test with synthetic hotkeys pastes into whatever has focus — including the user's live agent
  pane. Before such a test, check the target (`herdr agent list` focused pane, frontmost app) or run with
  Accessibility off so the text only lands on the clipboard; tell the user before, not after.
