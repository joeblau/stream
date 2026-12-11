# Portable show native entry

A `.streamshow` opened through LaunchServices, Finder drop, or File › Import Show Package reaches the retained single-workspace Studio's `ShowPackagePreviewSheet`. The producer explicitly reviews the package name, scenes, file count, included-media status, and redaction notice, then chooses **Merge into Current Show** (default for scene packages, deduplicating conflicting scene names) or **Replace Current Show (keeps backup)** (default for full shows, recording a pre-import backup via `ProjectDocumentHistory` before replacing and reloading `StudioRuntime`). Opening a file does not start capture, recording or publishing.

`StudioPackageOpenReceiver` receives this application's public `aevt/odoc`
open-document event. The observed shipping single-Window SwiftUI route closed
the only Studio window during native file delivery before its `onOpenURL`
callback ran. The receiver preserves that single window and passes the original
Foundation file URL to the existing preview/import code. Other `onOpenURL`
delivery remains wired independently. It binds weakly to the persistent
Workspace, retains at most eight early package URLs and rejects multiple
packages with a visible error. Non-file and non-package inputs are discarded.
Actual application termination releases the receiver and its early URLs.

## Native qualification

From the repository root, with a clean vendor checkout available:

```sh
STREAM_VENDOR_ROOT=/path/to/clean/apple/Vendor \
PORTABLE_NATIVE_BUILD_PATH=/tmp/stream-portable-native-derived \
zsh apple/scripts/run_portable_show_native_harness.zsh
```

The runner generates a unique fixture app from the shipping `@main` app, root
window, delegate and package receiver. Its defaults, credential storage,
provider transport, capture and permission boundaries are fixture-only. It
signs each nested dylib/framework before the owned app ad hoc and verifies the
entire bundle with `codesign --verify --deep --strict`. This includes Xcode's
preview/debug dylibs when present. It verifies exactly the App Sandbox, user-selected
read/write and app-scope bookmark entitlements. There are no network, device,
Keychain, App Group or debugging entitlements. It never changes default file
associations, TCC, system devices or another application's state.

The actual native checks cover:

- Reading an owned sibling file is denied before a native file grant.
- Hot and cold `NSWorkspace` open-file delivery reaches one preview and one
  Studio window; repeated delivery after a runtime switch uses the same current
  Workspace. Import remains an explicit command, delayed beyond event return.
- Actual shipping import/Apply retains copied LUT bytes, remaps scene and asset
  IDs, redacts credential/private endpoint/bookmark sentinels and preserves the
  transferred package bytes. Another import stages a distinct project.
- A real `NSItemProvider` file URL reaches the shipping drop/preview boundary.
- A native granted PNG repairs the imported missing linked asset through the
  shipping asset library, creates a real app-scope bookmark and remains readable
  after normal Quit and cold sandbox restart. Unrelated ungranted data remains
  denied on restart.
- Repeated non-package delivery and a native multi-package event preserve the
  current selection/window without implicit import.

The fixture only observes URLs at the shipping decoder; it installs no
substitute event handler and holds no additional package security-scope lease.
File identity assertions use the owned vnode identity to accommodate Foundation
spelling `/tmp` as `/private/tmp`; all production IO retains the original URL.
Artifacts and the unique fixture app container remain available after the run.
The runner copies bounded native receipts into its owned artifact directory;
runtime persistence and app-scope bookmark bytes remain in the unique container.
Controlled cancel/drop commands also observe the actual native preview-sheet
dismissal/presentation before acknowledging the next gesture, so an old sheet's
binding callback cannot outrun the synthetic wire sequence. All package IO and
repeated-import assertions remain on the shipping Workspace.
The child lifetime is bounded to 110 seconds, the parent to 100 seconds; native
receipts, file readiness and normal Quit have separate bounded waits.

## Limits

The real shipping `NSOpenPanel.runModal` is exercised using public local
`NSEvent` dispatch. On the qualified local host it returned cancellation; the
runner reports **UNQUALIFIED** and never substitutes a successful response or
selected URL. The native picker keyboard path needs manual qualification.
`NSItemProvider` delivery proves the typed drop boundary, not a physical pointer
sweep. Explicit `NSWorkspace` open-file delivery proves the LaunchServices path,
not physical Finder double-click. Physical missing-device repair, release
signing/notarization and other macOS versions remain separate qualification.

Local evidence uses macOS 27.0.1 on Apple Silicon and Xcode 26.6. The baseline
window-close trace is `/tmp/stream-portable-native-close-notification.log`; the
shipping receiver runs are `/tmp/stream-portable-native-shipping-receiver.log`
and `/tmp/stream-portable-native-shipping-complete.log` (the latter adds actual
repeated non-package and multi-package delivery checks).
The acceptance criteria in #155 remain subject to the explicit native picker
and physical interaction limits above.

The dedicated `Native show packages` workflow runs the signed sandbox fixture,
actual read/import ownership fixture and four portable Core tests on Apple
Silicon and Intel runners. Logs, synthetic package bytes, bounded native receipts,
exact entitlement declarations and Core test results are retained for 14 days.
A missing WindowServer or failed native delivery fails qualification; a canceled
chooser is reported as **UNQUALIFIED** and cannot establish picker acceptance.
The combined local branch passed the signed sandbox fixture after merging the
current native guest baseline and main; its final log is
`/tmp/stream-portable-native-final-artifacts.log` (Xcode 26.6, macOS 27.0.1, ARM).

## Frozen combined-source verification, 2026-10-21

The combined source at `703e8b9` was built and exercised again from an isolated
worktree on Mac15,8, macOS 27.2 (26B118), Xcode 27.2 (27B5038j), arm64. This
source includes the native intake/read-ownership changes together with the
recursive folder-media export, explicit unavailable-media errors, bounded
manifest/document reads, guest-title/public-chat preservation and actual signed
metadata audit changes from main.

The freshly built, ad hoc signed sandbox app passed hot/cold LaunchServices
intake, a real typed `NSItemProvider` drop, explicit import/Apply, distinct-show
conflict handling, scene/asset/LUT remapping and bytes, private sentinel
redaction, actual denied ungranted reads, granted linked-asset repair, normal
Quit/cold restart with the persisted app-scope bookmark, unchanged source
package bytes, repeated non-package delivery and multi-package rejection. The
exact three sandbox/file/bookmark entitlements and nested signature seal were
verified before launch. Eight PortableShow tests and three StudioProjects tests
also passed against these production sources; five distribution-audit fixture
tests passed separately. Signature metadata fixtures are not a notarized release.

The real shipping `NSOpenPanel` attempt again canceled/aborted and remained
**UNQUALIFIED**. Read-only session inspection reported
`CGSSessionScreenIsLocked = 1` with `loginwindow` foreground. Owned-process input
guards refused events into another foreground process; no unlock attempt or
permission change was made. Successful keyboard picker selection requires an
unlocked session. The physical Finder double-click, pointer drag and device
repair limits above remain explicit.

Fresh logs: `/tmp/stream-portable-final-build-20261021.log` and
`/tmp/stream-portable-final-native-20261021.log`. The run retained native receipts
and synthetic package bytes in
`build/portable-show-native-validation/artifacts-d7b88e40-0b39-4990-969a-54cb9fdba6f9`
of the isolated worktree. The unique owned app container and bookmark remain
available under the fixture bundle identifier printed in the native log.


## Package confirmation and drop intake, 2026-10-22

The shipping drop receiver now reads up to eight file-URL providers before
choosing a package. A non-package first item no longer hides a later package;
multiple packages produce the same one-package error as native open-file.
A newer file selection, chooser, import or canceled preview retires delayed
drop authority. Failed or incomplete providers produce a readable error.
Successful previews clear older intake errors, and scene names may repeat
without duplicate list identities. Import revalidates the package against the
manifest shown in its preview; changed packages require a new preview before
creating any project files or catalog entry.

The fresh `40d0737`-based native fixture passed these actual `NSItemProvider`
mixed/multiple/delayed delivery cases and changed-preview rejection, together
with hot/cold LaunchServices intake, explicit import/Apply, sandbox denial,
scoped missing-asset repair and cold restart. Log:
`/tmp/stream-wave2-projects-native-20261022.log`. These typed-provider checks do
not claim a Finder pointer gesture. The shipping native chooser was attempted
and canceled/aborted, so successful keyboard selection remains UNQUALIFIED.
No unlock, permission, default association or personal settings change was made.


## File-backed media and package consistency, 2026-10-22

Export now promotes ordinary bookmark-backed video, sound pads, playlist tracks,
scene sounds, and stinger media into the package snapshot's asset registry.
Include media retains each grant through copying; references-only exports retain
repairable asset IDs without the grant. The active profile is unchanged. Imported
playback resolves those IDs through Assets, and same-ID file repair retires the
old decoder before reloading. Transition bookmark data is explicitly redacted;
its asset reference remaps with the copied media. Clearing or choosing a new
stinger removes the previous library binding.

Preview and import verify the actual consumed document bytes against the manifest.
Imported media is checked again in staging before the new project becomes visible.
Unsupported asset-library versions, duplicate IDs, escaping copied paths, and
undeclared copied content are rejected by both preview and import.

The signed native media run in
`/tmp/stream-wave2-projects-native-final-run-20261022.log` passed package promotion,
malformed-metadata rejection, import and actual copied-video decoding after the
original file was removed. It then failed its bounded 35-second media receipt at
sound-pad playback. An owned-process sample located the stall in
`AVAssetReader.startReading` through AudioQueue XPC and HAL property access;
`/tmp/stream-wave2-portable-media-owned-hang.sample.txt` retains the evidence.
The driver cleaned up its owned app; no system audio reset or permission change
was performed. This failure remains a qualification limit, and is not a passing
sound-pad decode result.

`STREAM_PORTABLE_CONTENT_ONLY=1` selects a separate, explicitly limited native
fixture: package promotion/redaction, original-file removal, real copied-video
decoding, copied WAV content through `AVAudioFile`, missing linked access and
same-ID Assets repair. It omits the blocked sound-pad `AVAssetReader` path and
native picker attempt; a pass cannot establish either criterion. Build-only mode
(`PORTABLE_NATIVE_BUILD_ONLY=1`) verifies the exact signed app but runs no UI.


The final whole-source fixture build passed and its exact ad hoc sandbox signature
was verified in `/tmp/stream-wave2-projects-native-stinger-build-20261022.log`.
The separate content-only signed sandbox run passed in
`/tmp/stream-wave2-projects-native-content-20261022.log`: all malformed metadata
packages were rejected; video/pad/playlist/scene-sound/stinger references remapped
with grants excluded; original media files were removed; copied video decoded;
copied and same-ID-repaired WAV files yielded real PCM through `AVAudioFile`;
and the active profile remained unchanged. The app quit normally. Its receipt
records `mediaContentQualified: true` and `mediaQualified: false`, preserving the
full sound-pad qualification limit. Bounded receipts and package artifacts are in
`build/portable-show-native-validation/artifacts-d24f5aae-0461-4645-9682-9f803d73703a`
of the isolated worktree. Twelve PortableShow/StudioProjects tests also passed in
`/tmp/stream-wave2-projects-core-tests-20261022.log`, including stinger grant
exclusion and asset-ID remapping. The library-aware engine separately passed all
five actual lifecycle cases in `/tmp/stream-wave2-projects-lifecycle-20261022.log`.


## Production audio-only portability, 2026-10-22

Audio-only media now decodes through `AVAudioFile` in production. Unlike the
video route, this path creates neither `AVPlayer` nor `AVAssetReader`; it opens
no playback device. The same monotonic Core Media host clock drives position,
with bounded native-rate PCM reads delivered through the existing soundboard
pump, channel ingest, faders/effects and Program mix. Video playback retains
its existing player/reader route. Apple documents that
[`AVAudioFile` reads files as PCM buffers](https://developer.apple.com/documentation/avfaudio/avaudiofile).

Pause freezes the source-position anchor and rewinds its bounded lookahead for
resume; seek/restart/loops reset the anchor and source frame. A playing-only
position/end observer preserves audition end behavior without requiring a
render pull. Scope ownership, load-generation checks and terminal sample drain
remain shared with video playback. Delayed pulls skip obsolete source frames
without discarding the first valid chunk at the admission edge. A nonpositive
trim span produces a stable readable error with no clock/decoder churn; editing
the trim repairs the same source.

The full signed sandbox fixture uses the real production soundboard decoder and
unchanged mixer ingest. It requires actual PCM and nonzero Program mix both
from copied media after original-file removal and after same-ID linked-asset
repair. The bounded `media-qualification.json` receipt retains both source and
mixed-chunk counts. It substitutes no fixture decoder or successful panel result.
The previous HAL-stall log remains historical evidence of the before behavior.
Successful native keyboard chooser selection remains a separate open check.


Final revised build/signature audit:
`/tmp/stream-wave3-portable-audio-native-range-build-20261022.log`.
Final full native run passed in
`/tmp/stream-wave3-portable-audio-native-final-run-20261022.log`, including all
previous native intake, import, copied video, sandbox repair and restart checks.
The receipt in
`build/portable-show-native-validation/artifacts-d9190b11-edc2-4eda-b361-52039fb7c7c9/native-receipts/media-qualification.json`
records two copied PCM chunks and one nonzero copied Program chunk, then two
repaired PCM chunks and one nonzero repaired Program chunk, after removing the
original files. This resolves the earlier audio-only sound-pad decoder limit.
The real chooser still canceled/aborted and remains UNQUALIFIED.

Nine focused strict Swift 6 cases also passed in
`/tmp/stream-wave3-portable-audio-zero-trim-20261022.log`: actual WAV, 44.1 kHz
mono AIFF and AAC/M4A; source-frame trim/seek and pause/resume; host timestamps
and frame durations; loops/end/recovery; delayed/starved pulls; zero-trim error
and repair; stale loads, scope release, terminal PCM drain and animated callback
retirement. These tests retain the production decoder and clock; their external
bookmark boundary counts owned scope tokens without claiming a sandbox grant.

## Single-workspace Studio restoration and keyboard sheet qualification, 2026-12-11

Portable `.streamshow` export, preview, conflict-safe import (`mergeScenes` and
`replaceShow`), `.cube` LUT packaging/reloading (#108 AC 3), and post-import
repair summaries (`ShowImportRepairSummary` / `ShowImportRepairBanner`) were
restored directly into single-workspace Studio without reintroducing the removed
multi-project catalog or project browser:

- `apple/project.yml` exports `com.joeblau.stream.show` (`.streamshow` package)
  under `CFBundleDocumentTypes` and `UTExportedTypeDeclarations`.
- `StudioPackageOpenReceiver` restores `aevt/odoc` delivery (installed in
  `RecordingTerminationDelegate.applicationDidFinishLaunching` and shut down on
  termination) alongside `.onOpenURL`, `.onDrop(of: [.streamShow, .fileURL])`,
  and File menu commands (`Import Show Package…` `⌘O`, `Export Show Package…`
  `⇧⌘E`, `Export Selected Scene…`).
- `StudioWorkspace` provides generation-fenced preview reads, bounded drop
  intake, full-show and selected-scene export (filtering `AssetLibraryDocument`
  to referenced assets including `.cube` LUTs), durable `mergeScenes` (appending
  remapped scenes/sources/assets/LUTs/styles/macros/soundboard/decks with
  `"Name (Imported)"` deduplication), and atomic `replaceShow` (recording a
  `ProjectDocumentHistory` backup before replacing and reloading `StudioRuntime`).
- `ShowPackagePreviewSheet` provides keyboard-accessible `Cancel` (`Escape`) and
  `Import` (`Return` `.defaultAction`), conflict mode selection, and redaction
  notices; `ShowImportRepairBanner` links directly to Settings › Assets and
  Settings › Sources when imported linked assets/LUTs or redacted hardware
  sources need attention.

Verified on Mac (arm64), macOS 27.2.1 (26B131), Xcode 27.2 (27B52) in an
unlocked desktop session (`kCGSSessionOnConsoleKey = 1`, `kCGSessionLoginDoneKey = 1`):

- **Signed sandbox native harness** (`zsh apple/scripts/run_portable_show_native_harness.zsh`,
  artifacts in `apple/build/portable-show-native-validation/artifacts-94782443-0bda-4d48-899d-6d76e0e48b6c`):
  - Ad hoc deep signature and exact three sandbox/user-selected/bookmark
    entitlements verified.
  - Real `ShowPackagePreviewSheet` keyboard **Escape** (`keyCode 53`) dismissed
    the preview sheet without mutating scenes; reopening via LaunchServices and
    sending **Tab** (`keyCode 48`) + **Return** (`keyCode 36`) confirmed the
    real `Import` `.defaultAction` button and executed `replaceShow` with a
    pre-import backup, remapped scene/asset IDs, loaded 2³ `.cube` LUT
    (`lutLoadedDimension == 2`), and populated `ShowImportRepairSummary`
    (`Missing linked PNG`, `Studio Camera`, `Demo Display`).
  - Real `NSItemProvider` single-scene drop defaulted to `mergeScenes`,
    deduplicated `"Native Imported Scene"` to `"Native Imported Scene (Imported)"`,
    and preserved the copied `.cube` LUT and linked PNG; mixed, multiple,
    deferred, and changed-manifest drops all passed.
  - Real LaunchServices PNG grant repaired the missing linked asset via an
    app-scope bookmark; production `AVAudioFile` sound-pad decode produced
    `copiedPCMChunks: 2`, `copiedProgramChunks: 1`, `repairedPCMChunks: 3`,
    `repairedProgramChunks: 2` after original file removal (`media-qualification.json`).
  - Cold sandbox restart preserved persisted scenes, remapped IDs, loaded 2³
    `.cube` LUT, and readable app-scope bookmark while denying unrelated sibling
    reads; source `.streamshow` bytes stayed identical.
  - Cold LaunchServices open-file launch and multi-package rejection passed.
  - Real out-of-process `NSOpenPanel` Powerbox modal still cancelled/aborted
    under local `NSEvent` dispatch and remains honestly reported as **UNQUALIFIED**
    (in-process `ShowPackagePreviewSheet` keyboard Escape/Tab/Return **PASSED**).
- **Single-workspace + `.cube` LUT harness** (`zsh apple/scripts/run_studio_workspace_harness.zsh`):
  PASSED full-show & selected-scene `.cube` LUT export (verifying unreferenced
  assets are excluded from selected-scene packages), `mergeScenes` deduplication
  and `LUTTableStore` reload, missing-LUT repair summary on references-only
  import, and `replaceShow` backup + reload.
- **Core + ownership + generation + transaction suites**:
  - `StreamCoreTests/PortableShowTests`: 10/10 passed (including `.cube` LUT
    `assetID` remapping and `audience-styles.json` portability).
  - `test_package_read_generation.py`: 4/4 passed.
  - `run_package_read_methods_harness.zsh`, `run_package_import_transaction_harness.zsh`,
    and `run_package_read_harness.zsh`: all PASSED.
  - `Studio` build + `validate_desktop_distribution.py`: PASSED.
