# Inspector and development lifecycle verification

The inspector filters the studio's existing paged command catalog by live
resource type and category. It does not generate source/target combinations or
create resource IDs. Scene, layer/source, overlay, guest/slot, destination/event
and show-profile bindings retain their stable IDs after rename, deletion,
project changes and reconnect. Missing resources stay visible and require an
explicit replacement; a disconnected source is distinguished from a deleted
source. Feedback-only audience keys are explained as displays, and remote
ending keys explain that exact-target confirmation occurs in Stream Studio.

Camera/screen assignment uses the bounded `argument: "source"` descriptor with
`sourceKind: "camera" | "screen"`. A separate picker reads matching existing
`source.<UUID>.effects.bypass` descriptors, including their `sourceAvailable`
state. Choosing the layer does not silently choose a source. Apply submits
only the command ID and selected source UUID in `text`. Native/plugin owners
validate and execute this additive descriptor after integration; the inspector
never persists authority, confirmation, session or event-approval tokens.

Gain, dial step, PDF page and marker UTF-8 length are checked before submission.
Live snapshots preserve drafts and readable validation errors. New acknowledged
settings replace drafts. Old socket callbacks and another action's context
cannot replace a new inspector registration or silently redirect a binding.

## Reproduce

From this directory on macOS with Node 24 and Xcode command-line tools:

```sh
npm ci --ignore-scripts
npm run check
npm test
npm run test:browser
npm run package
npm run test:install
```

`test:browser` launches a separate headless Chrome with a unique temporary
profile and owned loopback HTTP/WebSocket peers. It uses the shipped HTML/JS,
real DOM selection and actual WebSocket registration. `CHROME_BIN` can identify
a Chrome executable; missing Chrome fails the check. It covers resource
filtering, rename/delete, project changes, draft preservation, UTF-8 validation,
confirmation visibility, a 320px panel, typed source selection, context
isolation and a real socket close/new registration retaining the binding without
replaying a bind. `STREAM_INSPECTOR_SCREENSHOT` optionally saves an owned PNG.
It never opens Stream Deck, reads an operator browser profile or uses Keychain.

`test:install` is an explicit development-link check using the pinned official
CLI. It copies the built plugin under a random, collision-checked fixture UUID,
isolates its loopback port from `32145` to `9` so it can never reach or pair
with a running Stream Studio (there is no native credential-helper binary;
automatic pairing uses Elgato-signed deep links), validates it, links/discovers
it, updates and relinks its version, then unlinks it. Cleanup removes only the
exact verified owned symlink. The original plugin inventory must match
afterward. It never changes developer mode, imports/switches a profile or
touches the production plugin's pairing. This is a real supported development
link/update/unlink test; it is not a signed package-install test.

Local results on 2026-12-11 (SDK 3.0.8, Node 24, `@elgato/cli` 1.10.1, macOS
Stream Deck 7.6.1.23033): `npm run check` passed; all 37 protocol/SDK/inspector/
profile tests in `npm test` passed; `npm run test:browser` passed with real
headless Chrome; `npm run profiles:check` passed; `npm run package` passed
manifest validation, packaged `dist/com.joeblau.stream-studio.streamDeckPlugin`
and synced `installer/com.joeblau.stream-studio.streamDeckPlugin` (bundled into
`Stream.app` for **Stream → Reinstall Stream Deck Plugin…**); and `npm run
test:install` passed official CLI link/discovery/update/unlink with the original
plugin inventory unchanged. No native helper binary is built or shipped.

## Requirements still open in #152

Three deterministic stream/record/interview 15-key profile candidates are
bundled and registered. Their public MIT template, reproducibility and package
contents are checked. On 2026-12-11 against Stream Deck 7.6.1.23033, opening
`stream-15-key.streamDeckProfile` and `record-15-key.streamDeckProfile` prompted
a modal `ESDProfileImportDialog` (blocking non-interactive import; queuing
`interview-15-key.streamDeckProfile` while awaiting confirmation returned
`Another operation is already in progress`). After interactive confirmation,
Stream Deck converted both V1 archives into `ProfilesV3/*.sdProfile`
(`Version: "3.0"`) with resolved `com.joeblau.stream-studio` v0.1.6.1 actions
and exact unbound `commandID` settings (no `projectID`), but truncated both to
4×2 (8 keys) on the configured Stream Deck + (`20GBD9901`). Full 3-of-3 15-key
(`20GAA9901`) import acceptance and hardware verification remain pending.
Manual editor export is an alternative producer, not an original issue
requirement. See [profile candidates](profiles/README.md).

The bundled SDK suite explicitly exercises standard keypad, Plus dial,
six-key Mobile and three-key Pedal configurations against owned peers. It saves
stable settings, loses an acknowledgement, stops and relaunches the actual
plugin process and restarts the owned native TCP listener. Fresh feedback and
explicit dispatch return without command replay or settings rewrite. These are
protocol/configuration proofs, not physical device delivery measurements.

Actual package install/update/uninstall remains separate from the existing
owned development-link lifecycle. Marketplace submission remains a distinct
release action. No profile import, personal device action, app configuration,
session unlock or permission change is performed by these software checks.

Official references: [property inspector protocol](https://docs.elgato.com/streamdeck/sdk/references/websocket/ui/),
[profile creation and bundling](https://docs.elgato.com/streamdeck/sdk/guides/profiles/),
[CLI commands](https://docs.elgato.com/streamdeck/cli/intro/), and
[profile export/packaging](https://docs.elgato.com/stream-deck/profiles/packaging/).
