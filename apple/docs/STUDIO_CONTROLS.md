# Studio keyboard controls and accessibility

Press **Shift-Command-P** or open Settings > Keyboard to search studio
commands. Use arrows to select a result and Return to run it. The palette shows
current availability and the reason a command cannot run. Commands are checked
again by the shared dispatcher when invoked.

**Shortcuts** records additional bindings for a command. The initial Command-1
through Command-9 mappings point to scene UUIDs, so rename and reorder preserve
them. Command-L controls the current stream and Return performs Take. Shortcuts
live in `stream.shortcuts.v1.json` inside the selected project. Multiple keys may
address one command, but one key combination cannot address two commands. A
deleted target retains an explicitly missing mapping and never addresses a new
resource by position. Keys describe physical positions; their recorded labels
help identify them on the keyboard used to configure the project.

Native editing/file/navigation and existing annotation/presentation menu keys
are reserved. Production shortcuts are suppressed while typing in Stream, in a
sheet, and on auto-repeat. Return also preserves native control activation.

Global shortcuts start disabled. Enable the machine-local global switch and
choose **Global** for each binding. Global bindings require Command plus Option
or Control. Native macOS hot-key registration reports another app's ownership
instead of silently pretending registration succeeded. Global bindings are
unregistered on studio teardown/project switching. The master consent is omitted
from project files and exports. Global control still checks current targets and
availability, and never replays missed commands on reconnect.

The catalog covers scene selection, Take/Revert, layer and camera/PIP visibility,
audio mute/monitor/bus controls, media/playlist/sound transport, queued comments
and output start/stop. The native guest controller also supplies room actions and
current guest admission, Program/Monitor, screen approval, reconnect and removal
commands. Bindings target stable resource IDs; removed guests retain missing
mappings, and commands resolve against the current admitted connection before
execution.

Settings > General offers interface text size, increased interface contrast,
and reduced UI motion. Explicit interface captions scale with the text-size
setting on macOS, including the scene browser, layer editor, comments, settings
and command palette. Contrast uses opaque panel surfaces (`studioPanelSurface`
across Scenes, Program, and Studio inspector), borders and legible secondary
text alongside the native control appearance; media pixels retain their original
colors. System Reduce Motion also suppresses UI animations. These preferences
are machine-local.

Keyboard focus indicators are keyboard-only (`StudioKeyboardFocusMonitor`):
focus rings stay hidden during mouse/pointer clicks and appear only when
navigating with the keyboard (`Tab`, `Shift-Tab`/Backtab, arrow keys, or Full
Keyboard Access traversal), across both SwiftUI rows/tabs/buttons and custom
AppKit controls (PTZ motion, talkback hold, recording player).

The toolbar's Scenes and Inspector toggles hide or restore the side panels on a
laptop; Inspector houses Chat, Video, Audio, and Library tabs inside a
horizontal `StudioControlRow` that stays inside bounds at 250pt width and 20pt
text. Settings opens in its own window (`studio.settings`) and Settings >
General restores the default layout. The scene browser supports keyboard arrow
navigation in both thumbnail-grid (`↑`/`↓`/`←`/`→`) and list (`↑`/`↓`) modes.
Inline layer rows in scene disclosure (`SceneDisclosureDetails`) and the full
layer editor expose `AXButton` semantics, status values, and named
`Select`/`Hide`/`Show`/`Move Forward`/`Move Backward` actions to VoiceOver
while respecting layer locks. Mixer faders and buttons announce their channel,
value, and state; rapidly updating meters are excluded from the accessibility
tree. Chat's Follow New Messages toggle lets a producer keep the reading
position while messages arrive, and the header Search and Filter Messages toggle
reveals the filter field. Panel focus restoration waits until the split
collapse animation finishes (or runs immediately with Reduce Motion), falling
back to the canvas when its panel closes while preserving a surviving native
control when an unrelated panel changes. Settings, controller and permission
presentations preserve weak bookmarks to the original native control, including
the control that owns AppKit's shared field editor; removed or hidden controls
are never restored. Command Palette and Shortcut Editor sheets target and
restore the former first responder in whichever owned Studio window (`MainWindow`
or `StudioSettingsWindow`) opened them.

## Validation

Run `apple/scripts/run_studio_shortcuts_harness.zsh` for deterministic target,
persistence, conflict, text-entry/modal/auto-repeat, opt-in, disconnect/reconnect,
project isolation and future-version preservation checks.

Run `apple/scripts/run_local_shortcut_harness.zsh` on a logged-in Mac for owned
AppKit window and first-responder qualification. It installs the shipping local
event monitor and sends app-local `NSEvent` fixtures through `NSApplication`.
The shipping catalog/dispatcher performs real scene selection, Take,
rename/reorder/delete and locked-layer rejection/recovery. Native text fields,
multiline editors and buttons retain typing/Return. An actual attached sheet
suppresses parent commands while explicit binding capture remains available.
The shipping SwiftUI palette receives text, Down and Return through its actual
search editor, executes the selected command once, dismisses and restores the
original field focus. Repeats cannot collapse palette presentation. Other owned
windows and monitor removal are checked too.

The runner uses temporary documents/preferences and generated tool-only
credential/microphone boundaries. It never registers global hotkeys, starts
capture/publishing, controls another application or injects `CGEvent` input.
Missing WindowServer access is explicitly unqualified (exit 77); a stalled
fixture fails within 45 seconds. These fixtures establish local event dispatch,
not physical keyboard input, device reconnect, global foreground-app control or
accessibility traversal. Build `StreamMac` separately for the complete app.

Run `apple/scripts/run_global_shortcut_harness.zsh` for the shipping Carbon
registration path with a separate owned application in front. It requires
existing event-post access and never requests a permission grant. Temporary
preferences and a temporary application isolate the test chord. Synthetic
WindowServer events verify both opt-ins, repeated press/release, ordinary input
in the foreground application, current command availability without replay,
palette suppression, disabling the master switch and unregistering on teardown.
The foreground helper restores the previous application and has a 20-second
watchdog. Missing access or an occupied chord exits 77. The local native run on
2026-10-21 passed; this does not qualify physical keys or arbitrary third-party
applications.

The `--modal-only` variant needs no event-post access or foreground application.
It sends owned Carbon events through the installed shipping handler while an
actual unattached AppKit application-modal session is open. This reproduced a
global command escaping the modal guard; the controller now checks
`NSApp.modalWindow` as well as its attached sheet. The regression passes
suppression, no replay on dismissal and a fresh deliberate press afterward.
A later full foreground run on this host could not activate its owned helper
and correctly exited 77 before posting input; the earlier successful run and
this environment limitation are separate evidence.

The workspace runner has three separate accessibility paths:

- `--accessibility` walks and invokes the owned studio through a separate public
  AX client. It never requests trust or controls another application.
- `--accessibility-local` queries actual mounted objects through the public
  native accessibility selectors. It does not fabricate SwiftUI semantics; an
  unavailable virtual element tree is explicitly unqualified.
- `--accessibility-native-controls` checks the mounted AppKit controls,
  process-local keyboard events, focus restoration and production style
  rendering. It cannot qualify an unavailable SwiftUI virtual accessibility
  tree and says so in its result.

The 2026-10-22 host session is locked. Existing AX trust was present, but external
AX exposed no owned window and direct native selectors exposed only native
controls/chrome rather than SwiftUI virtual labels and actions. No unlock,
permission grant, global key event or VoiceOver/system setting change was made.
The actual semantic label/action/order check remains open for issue #90. Native
control/render checks and their exact results are recorded separately; they are
not a substitute for that remaining check.

The final scoped native run on Mac15,8 / macOS 27.2(26B118), dated 2026-10-22,
built all native harness sources and exited 0. It exercised the shipping mounted
scene-search control, actual process-local Shift-Command-P/Escape/Tab events,
settings dismissal and an actual attached AppKit sheet through the production
focus notification attachment. The original field editor/control survived
restoration. The 13→20 point preference grew the native search callout by over 40%,
to 18.4615 points; the production relative caption fitting size grew 121×14 to 175×20.
At 1024×640 the actual root inherited text size, contrast and reduced-motion
preferences. These are native font/environment observations, not a completed
check of every primary-control boundary.

Actual original PCM drove the real software mixer to 0.79999995 pre-fader peak
while production meter polling preserved the native scene-search owner. All 24
incoming chat queue fixtures were accepted without replacing the native chat
search field editor. The owning fader remains a virtual SwiftUI control with no
native NSSlider descendant here; its own-focus and accessibility-action checks
are still unqualified. The software-only meter fixture explicitly disables
Voice Polish, Audio Unit inserts and monitoring; it makes no DSP claim.

The native bitmap's normal red reference did not match its comparison control,
so contrast pixels remain unqualified. The production contrast implementation
is present and compiled; this result does not establish an actual media color
change or a successful visual contrast comparison. The current actual evidence,
run hash and precise remaining scope are in
[`STUDIO_ACCESSIBILITY_2026-10-22.json`](STUDIO_ACCESSIBILITY_2026-10-22.json).

Queued native focus restoration also checks ownership when the callback runs.
A new presentation, newer restoration request or changed/detached window retires
older queued work, including its fallback. A missing scope cannot execute a
fallback without a corresponding saved bookmark. Normal same-window updates do
not cancel a valid restore, and child/parent presentations retain their own
bookmarks.

Run `apple/scripts/run_studio_focus_restoration_harness.zsh` for the small native
regression. It compiles the production coordinator/attachment directly and uses
mounted AppKit text fields/shared field editors, real attached sheets and the
actual main queue. The 2026-10-22 baseline reproduced six stale outcomes before
the fix; the corrected source passes all six cancellation checks plus positive
restoration, nested presentation and sheet-notification checks. The
`--reproduce-stale` mode expects the pre-fix defects and is intended only for
baseline source. No full app build, semantic AX tree, permission or global input
is required. See [`STUDIO_FOCUS_OWNERSHIP_2026-10-22.json`](STUDIO_FOCUS_OWNERSHIP_2026-10-22.json)
for exact source/run hashes and both transcripts.

### 2026-12-11 unlocked-session accessibility qualification (Issue #90)

Verified on an unlocked macOS 27.2.1 (`26B131`) arm64 host with existing AX
trust (no permission/VoiceOver/global setting changes; no live capture or
publishing):

- **Full `Studio` build**: `cd apple && xcodegen generate && xcodebuild build -project Stream.xcodeproj -scheme Studio -destination 'platform=macOS' -derivedDataPath build/desktop CODE_SIGNING_ALLOWED=NO -skipPackagePluginValidation` — **BUILD SUCCEEDED** (0 warnings in touched files).
- **External public AX IPC (`run_studio_workspace_harness.zsh --accessibility`)**: **PASS (exit 0)**.
  - Verified panel order (`Scenes panel`, `Program panel`, `Studio inspector`), single `PROGRAM` screen, toolbar `Public Go Live`/`Record`, and `Chat`/`Video`/`Audio`/`Library` inspector tabs (`baseline-1440x900`: 62 elements; `inspector-video-tab`: 126 elements).
  - Verified `StudioKeyboardFocusMonitor` suppresses focus rings on pointer clicks and enables keyboard focus visibility on `Tab` and arrow traversal.
  - Verified `SceneBrowserView` accessible container labels/identifier (`studio.sceneBrowser.scenes`) and arrow navigation in both grid (`→`/`←`/`↓`/`↑`) and list (`↓`/`↑`) modes.
  - Verified `SceneDisclosureDetails` inline layer `AXButton` semantics, status values (`Visible`/`Hidden`/`Locked`), `Select`/`Hide`/`Show`/`Move Forward`/`Move Backward` custom actions, and lock enforcement.
  - Verified separate `StudioSettingsWindow` (`studio.settings`) exposes all 18 groups across 24 `AXRow`s, toggles Increase Contrast, selects Transitions, attaches and restores `⇧⌘P` Command Palette focus inside Settings, and restores main-window `Search scenes` focus on close.
  - Verified `Tab` traversal, `Search and Filter Messages` -> `Filter messages…`, animated `Inspector` split collapse fallback after completion, `1024×640` compact fit + 20pt text scaling (`Preview off` 16→24pt, `Scenes` 16→24pt, `Inspector tabs` within bounds, `accessibility1`/contrast/reduceMotion), main-window `⇧⌘P` -> `Escape` field-editor restoration, Display P3 -> sRGB contrast pixels (`[0, 3000]` preserving `[255, 0, 0, 255]` red media), live PCM mixer AX increment/mute/focus stability, and 24 incoming chat updates focus stability.
- **Scoped native controls (`--accessibility-native-controls`)**: **PASS (exit 0)** (native search font 18.46pt at 20pt preference, caption growth 121×14→175×20, contrast `[0, 3000]`, PCM peak `0.7994157`, 24 chat updates).
- **Direct in-process selectors (`--accessibility-local`)**: **exit 77 (UNQUALIFIED)** as expected on macOS because SwiftUI's virtual tree is exposed over external AX IPC (`--accessibility`), not direct in-process `NSAccessibility` selectors (12 native chrome elements).
- **Control rows & layout**: `python3 apple/scripts/test_studio_control_rows.py` — **PASS (50/50 cases: 20 Inspector tab 11–20pt overlay/legacy scroller cases at 250pt/420pt + 30 transport control cases)**; `python3 apple/scripts/test_annotation_toolbar_layout.py` — **PASS (192/192 cases)**.
- **Contrast pixel harness**: `python3 apple/scripts/run_studio_contrast_harness.py` — **PASS (exit 0)** (explicit sRGB red/green gates, archived Display P3 ICC reference, live native contrast `[0, 3000]` preserving `[255, 0, 0, 255]`).
- **Focus restoration, shortcuts, gain, PTZ, talkback, workspace modes**:
  - `run_studio_focus_restoration_harness.zsh` — **PASS** (all positive + 6 stale-cancellation checks)
  - `run_studio_gain_accessibility_harness.zsh` — **PASS**
  - `run_studio_shortcuts_harness.zsh` — **PASS**
  - `run_local_shortcut_harness.zsh` — **PASS**
  - `run_ptz_control_authority_harness.zsh` — **PASS**
  - `run_native_talkback_button_harness.zsh` — **PASS**
  - `StudioWorkspaceHarness` `--scene-reordering`, `--layer-geometry`, and default workspace modes — all **PASS (exit 0)**
- **Standalone `SceneSelectionButton` C AX harness (`run_scene_selection_native_harness.zsh --public-cax-child`)**: external public C AX **PASS** (`clientTrusted=true`, `ownWindow=true`, `nodes=11`, stock SwiftUI baseline & production `SceneSelectionButton` role/label/value/`AXPress` verified); local key-routing tail exits **77** on non-CI hosts because `--owned-keyboard-setup` is intentionally gated to self-hosted GitHub Actions.

## Show macros

Settings > Macros creates named ordered sequences from the shared command
catalog. Edit a step's delay, condition and Stop/Continue failure policy, and
move steps with keyboard buttons. Run… lists every step and its current
availability before running. Future steps are checked again at execution time;
a currently stopped output may become available after an earlier step starts it.

Only one macro runs at a time. Output/Take transitions settle before the next
step, with a 30-second timeout; publisher or recording failures stop the sequence
unless that step explicitly uses Continue. Conflicting manual Start/Take/rundown
actions are rejected while a macro owns the sequence. Emergency Stop cancels the
macro before stopping its output. Cancel prevents delayed future steps, retains
completed actions and reports progress. Macros cannot invoke macros or use the
output toggle command. Launching a project never resumes an old macro run.

Macro documents contain stable command/resource IDs and policy only, stored in
`stream.macros.v1.json` within the project. Macro Run and Cancel are available in
the same shortcut catalog that hardware controllers consume. Test with
`apple/scripts/run_show_macros_harness.zsh`.
