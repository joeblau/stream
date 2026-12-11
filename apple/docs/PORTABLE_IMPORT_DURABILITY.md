# Portable import durability

In single-workspace Studio, an imported `.streamshow` package is committed to the
active workspace (`stream.scenes.v2.json`, `stream.assets.v1.json`, `Assets/`,
and companion documents) only after staged SHA-256 verification, remapping,
durable atomic write through `ProjectDocumentHistory`, and exact readback
verification of `stream.scenes.v2.json`.

- **Unresolved recovery refusal**: unaccepted `sceneRecovery` refuses import
  before copying any files and retains the preview for retry.
- **Pre-commit rollback**: a failed write before `stream.scenes.v2.json` changes
  (such as a blocked `History/stream.scenes.v2.json` directory) restores the
  prior `stream.assets.v1.json` and removes only newly copied `Assets/<newID>`
  directories, leaving pre-existing show files and assets untouched.
- **Intervening edits**: `mergeScenes` flushes and re-reads current durable
  scenes after detached package IO completes, preserving legitimate edits made
  while copying and deduplicating conflicting scene names.
- **Post-commit history pruning**: an error pruning old backups after atomic
  `stream.scenes.v2.json` confirmation keeps the committed show and its copied
  `.cube` LUT / media assets, reloads `StudioRuntime`, and reports a saved-show
  warning.
- **Retired cancellation authority**: closing the preview sheet or canceling
  the import task revokes commit and error authority while keeping `packageBusy`
  held until detached IO returns.
- **Ambiguous readback**: an unreadable or unexpected post-write readback keeps
  copied assets and the union asset registry on disk, sets `showWriteUncertain`,
  and blocks stale saves/imports until Studio reloads.

## 2026-12-11 verification (macOS 27.2.1, Xcode 27.2, arm64)

- `python3 -B -m unittest discover -s apple/scripts -p test_package_read_generation.py -v`:
  4/4 tests passed (validating both `run_package_read_harness.zsh`'s Ruby
  replacement with required `previewedManifest` binding and
  `generate_package_read_methods.py`'s 17-slice single-workspace extraction).
- `PACKAGE_METHODS_CORE_PRODUCTS="$PWD/apple/build/mac/Build/Products/Debug" zsh apple/scripts/run_package_read_methods_harness.zsh`:
  PASSED (slow/stale preview fencing, 4-read capacity retention across
  cancellation, malformed failure fencing, canceled-import commit refusal,
  explicit `replaceShow` + default `mergeScenes` commit).
- `PACKAGE_METHODS_CORE_PRODUCTS="$PWD/apple/build/mac/Build/Products/Debug" zsh apple/scripts/run_package_import_transaction_harness.zsh`:
  PASSED (legacy `StudioCatalogRead` preservation, unresolved `sceneRecovery`
  refusal, pre-commit `.cube` LUT asset rollback + explicit retry, intervening
  edit preservation during `mergeScenes`, post-commit immutable-backup pruning
  warning with retained `.cube` LUT bytes, retired throwing IO cancellation, and
  unreadable/unexpected readback uncertainty blocking until reopen).
- `zsh apple/scripts/run_package_read_harness.zsh`:
  PASSED against the full `StudioRuntime` graph (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`),
  verifying zero active outputs/recorders.

To reproduce using already-built matching `StreamCore` products:

```sh
PACKAGE_METHODS_CORE_PRODUCTS="$PWD/apple/build/mac/Build/Products/Debug" \
  zsh apple/scripts/run_package_import_transaction_harness.zsh
PACKAGE_METHODS_CORE_PRODUCTS="$PWD/apple/build/mac/Build/Products/Debug" \
  zsh apple/scripts/run_package_read_methods_harness.zsh
python3 -B -m unittest discover -s apple/scripts -p test_package_read_generation.py -v
zsh apple/scripts/run_package_read_harness.zsh
```
