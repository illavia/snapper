# CLAUDE.md

Snapper is a menu bar screenshot app for macOS by Jawaz Illavia, built to replace Snagit. Screenshots only,
no video. `README.md` is the user-facing documentation and the code map: read it first, and keep it
current when behaviour changes. This file holds what a new session needs that the README does not say.

## Ground rules

- Snapper is in daily use on the owner's Mac. The clipboard copy must never fail silently: that is
  why the app exists.
- Explain changes in plain English, and verify them yourself rather than asking the owner to test.
  Say plainly what you could not verify.
- Rebuilding and restarting the app while the owner works is fine.
- Never simulate key presses on the keyboard and never drive the mouse to test. Use the `snapper://`
  hooks and the in-app self-tests below.
- Never handle the Apple ID or the app-specific password. The owner types those.
- Do not change System Settings (Login Items, privacy switches). Ask the owner to.
- Commit after each working change with a short message, and push. The About panel's build number is
  the commit count, so it rises by itself.
- Commits use the owner's GitHub private address (`…@users.noreply.github.com`), set in this repo's
  git config. Do not change `user.email`: GitHub rejects pushes that expose the real address.

## Build, run, test

    ./build.sh && open /Applications/Snapper.app     # local build, installs and relaunches
    swift test                                       # stitching logic, 11 tests

- To compile without touching the installed app: `./build.sh --no-install` (builds and signs into
  `build/` only). `./release.sh --no-notarise` stops before anything is sent to Apple.
- `build.sh` signs with the **Apple Development** identity. Keep it that way: a stable identity is
  what keeps the Screen Recording permission across rebuilds. This build only opens on the Mac it was built on.
- Swift 6.4 toolchain, Swift 5 language mode, macOS 14+, no third-party packages. Keep it that way
  unless there is a strong reason.
- The build prints a few warnings (for example in `MainMenu.swift`). They are harmless.
- Log: `~/Library/Logs/Snapper.log`. Every capture writes size, clipboard result, file and timings.

## Releasing a copy for other people

    ./release.sh        # universal build, Developer ID signed, notarised, stapled, zipped

- Output: `build/release/Snapper-<version>.zip`. That zip, or the `Snapper.app` beside it, is the
  only thing to give anyone. Never the copy in `/Applications`.
- Do not send it through WhatsApp. A copy received that way would not open on the other Mac ("The
  application can't be opened") until the quarantine flag was removed by hand. Send a download link
  or an email attachment instead.
- The Intel half is confirmed running on a real Intel Mac on macOS 26 (24 Nov 2026): the menu bar
  menu opened. Captures on Intel have not been reported on yet.
- Uses the **Developer ID Application** certificate (team K9MT44M2RM, in the login keychain) and the
  keychain profile `snapper-notary`. Both are already set up.
- Notarisation waits on Apple. It is usually minutes, but the first submissions took 11 hours. Run it
  in the background. If one sticks at "In Progress", resubmitting the same zip is harmless and got an
  answer in 14 minutes. Check with `xcrun notarytool history --keychain-profile snapper-notary`.
- Verify before saying it is ready: unzip a copy, then `xcrun stapler validate` and
  `spctl --assess --type execute -vv` must report "Notarized Developer ID".
- Publish with `gh release create v<version> <zip> -R illavia/snapper --target <full commit sha>`
  (a short sha is rejected). The repo is public, so the release page is the link to give people:
  https://github.com/illavia/snapper/releases/latest
- Bump `CFBundleShortVersionString` in `Info.plist` by hand when a release means something.
- The Mac App Store is on hold by the owner's decision. It would need sandboxing and a different capture
  permission flow. Do not start it unprompted.

## Testing without a person

The app answers `snapper://` URLs. The list here is the full one (the README table is a shorter
summary); the handlers are in `application(_:open:)` in `App/AppDelegate.swift`.

- `open "snapper://rect?x=&y=&w=&h="` captures a rectangle with no picker. Coordinates are points from
  the top-left of the primary display. Add `&own=1` to include Snapper's own windows, which is how to
  photograph the editor, Settings, About, thumbnails and pins. Only the presence of `own` counts, so
  `own=0` includes them too: leave it out to exclude them.
- `snapper://selftest?kind=…` drives the picker and editor with synthetic events inside the app
  (`App/SelfTest.swift`): region, window, editor, texts, deselect, recolour, esctext, zoom, record,
  reopen, print.
- `printpdf?path=<image>&out=<pdf>` runs the real print job into a PDF with no panel and no printer:
  read the PDF to check page count, orientation and scaling. `selftest?kind=print` logs who would
  answer File > Print for the front window (the canvas in the editor, `HistoryWindowController` in
  history) and whether the editor shows its Print button. Neither touches the clipboard.
- `history?buttons=1` shows the hover ✕ on every capture so it can be photographed; a restart or
  plain `history` turns it off.
- `thumbtest?path=<image>[&snapshot=<png>][&trash=1]` shows the thumbnail for any file with its hover
  buttons, with no capture and the clipboard untouched; `trash=1` presses its Trash button, so only
  point that at a scratch copy.
- `settings`, `history`, `about`, `closepins`, `scrollrect` then `scrolldone`, `textrect`, `pinrect`.
- `scrollauto` presses Auto-scroll on a scrolling capture that is already open (same cautions).
- `scrollrect?…&auto=1` presses Auto-scroll at once. With the Accessibility permission that moves the
  pointer and turns the wheel on whatever is in the rectangle, so only run it when the owner expects
  it. Without the permission it only shows the system prompt and the bar's message. The launch line
  in the log says which: `auto-scroll permission: true|false`.
- `open?path=` opens a file in the editor. `thumbbuttons` shows the thumbnail's hover buttons so they
  can be photographed. `menushot?path=` opens the menu bar menu and saves a picture of it.
- `appearance?mode=light|dark` forces the look for this run only; any other value follows the system.
- `setshortcut?action=<capture|captureAlt|fullScreen|scrolling|text|pin>&key=<n>&mods=<n>`. `key` is the
  macOS virtual key code and `mods` the Carbon modifier sum (cmd 256, shift 512, option 2048,
  control 4096; so Shift-Option is 2560). Leave out `key` to clear that shortcut; `action=defaults`
  restores them all. The result is written to the log. This changes the real shortcuts: put back
  whatever you change.
- Scrolling capture is tested against a long local page served over `http://localhost` (a `file://`
  page does not reload reliably in Safari).

Test captures land in the real save folder, next to the owner's own captures. That is `~/Pictures/Screenshots`
by default, or whatever folder is chosen in Settings; the log line gives the exact path.

- Find yours from the log (`grep ' rect: .*file=' ~/Library/Logs/Snapper.log`), never with
  `ls -t | head -1`, which once picked up and renamed a real one.
- Move your test captures to the Trash when done, especially any that show the screen.
- A test capture replaces whatever is on the clipboard. Avoid running them while the owner is
  mid-task.

## Things that went wrong once

- **Lazy image decoding.** A `CGImage` from `CGImageSource` re-reads the file later. Saving over that
  file doubled the marks on reopen. Anything kept after its file may change goes through
  `inMemoryCopy()` (`Editor/EditStore.swift`).
- **Shortcut swaps.** `RegisterEventHotKey` returns -9878 if the keys are still held by another
  action. `ShortcutStore.registerAll()` unregisters everything first; keep that order.
- **Own windows in captures.** Snapper is left out as an app, except its ordinary windows at layer 0
  (editor, history, About), which are captured like any other app's
  (`CaptureEngine.ownWindowFilter`). Leaving out a list of windows instead missed the scrolling bar
  on the second display, which then sat in every frame and stopped them lining up.
- **Scroll stitching.** Cache the `SCContentFilter` (`RegionGrabber`), about 27 ms a frame; rebuilding
  it each frame loses fast scrolls. The stitcher restarts if its first frame never matches.
  Cells that do not change in place (side panels, floating bars, margins) are left out of the
  matching, and an offset is accepted when 85% of the rest agree; comparing whole rows failed on a
  browser window with a side panel.
  A frame that is mostly unmoved, or whose text is unmoved, is a change in place (a picture fading
  in), not a lost frame: the stitcher refreshes its picture (`.updated`). Without that, every later
  frame was compared with a picture the page no longer showed. When pictures load mid-scroll, an
  offset is also accepted at 50% if it stands 20 points clear of any other.
  Only cells with detail in them are compared: on a mostly white page (BBC News) blank cells
  agreeing made a wrong offset score 68% against 75% for the right one.
  With blank cells left out, a zoomed-in page has few cells to compare: the minimum is kept low
  (`rows / 4`), because a higher one silently skipped the correct offset.
  A zoomed page lands between pixels when it scrolls, so its text is drawn slightly differently in
  every frame: two frames a clean 427 rows apart agreed on only 32% of cells. When nothing else
  fits, `softOffset` lets each cell differ by half its step to the row above or below, and needs 70%
  agreement standing 30 points clear. The saved `good.png` and `bad.png` are what found this.
- **Debugging a scroll that will not line up.** Create the folder `~/Library/Logs/Snapper-debug`:
  when Auto-scroll loses its place it saves `good.png` (last frame that lined up) and `bad.png`
  there, and the log's `no match` lines give the best offset and its score. Delete the folder after.
- **Auto-scroll wheel turns.** Safari ignores pixel-unit wheel events; line units (what a mouse
  sends) work in Safari and Chrome, and the line count tunes itself each turn. iPhone Mirroring
  ignores both. Auto-scroll waits for the page to stop changing before each turn.
- **Text recognition** takes tens of seconds the first time after launch, so it is warmed up in the
  background at start.
- **Text marks** are drawn as solid labels. An outline or glow was unreadable on busy backgrounds.
- **Scrolling bar.** Done and Cancel are large, centred with Auto Layout, on an opaque bar. Each of
  those was asked for.

## Not yet checked by a real hand

Auto-scroll by the owner's own hand (it is checked through the hook on local test pages in Safari and
Chrome and on BBC News in Chrome), the print panel itself and paper from a real printer, Print… in the history right-click menu,
clicking the hover ✕ in history and the Trash button on the thumbnail,
trackpad pinch zoom in the editor, hover buttons with a real mouse, dragging the thumbnail into
another app, recording a shortcut with real keys, the £ sign in grabbed text, scrolling a PDF.

## Design choices already made

- Shortcuts default to Shift-Option-C/F/S/T/P. Region capture has a second slot for a
  one-key shortcut. Shortcuts are per user in Settings; do not hard-code anyone's.
- After every capture: clipboard, a PNG in the save folder, and a thumbnail. No prompts.
- Edits are non-destructive: the flattened PNG is in the save folder, the original and the marks are
  in `~/Library/Application Support/Snapper/Edits`.
- History is just the save folder. No database, nothing to maintain.
- Left out on purpose: video, delayed capture, cloud upload.
- Auto-scroll was left out at first and added on 29 Dec 2026 at the owner's request, as a button on
  the scrolling bar. It posts wheel events, so it needs the Accessibility permission, which only the
  owner can switch on.
- On macOS 27 that switch is not under Accessibility (that list is now only for assistive tools
  with an Apple entitlement). It is Privacy & Security > System & App Protection Override. The app
  asks with `AXIsProcessTrustedWithOptions`; `CGRequestPostEventAccess` alone showed nothing.
- A Windows version was considered on 17 Nov 2026 and parked: it is a full rewrite, needs a Windows
  machine to test on, and nobody has asked for it.
