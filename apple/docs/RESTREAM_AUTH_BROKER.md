# Restream authorization broker

Field on iOS and Studio on macOS support personal Restream applications. In Chat settings, enter your application's Client ID and Client Secret and choose Sign in with Restream. Register `streamchat://oauth` as a redirect URI and enable `chat.read` in the Restream developer dashboard. Each installation stores the user-supplied credentials and tokens in its local Keychain. Older installations can reuse the personal app client ID and secret. Sign in once to replace an old token or broker grant that has no verifiable owner. The app ships without shared client secrets.

The companion `workers/restream-auth` service supports deployments with a shared confidential client. For Studio, configure its HTTPS origin with the Xcode build setting `STREAM_RESTREAM_AUTH_ORIGIN` or the same environment variable for `bun studio`. A previously configured broker origin also selects this flow. Register the service's HTTPS `/oauth/callback` with Restream and provision its client secret server-side.

The native client creates a random verifier and state. The broker stores only its S256 challenge and creates an independent random provider state. The system browser visits Restream's official login URL with the broker's HTTPS callback. The broker atomically spends state before code exchange and retains the provider token pair server-side. Its fixed `streamchat://oauth` return contains attempt/state only: no provider code, refresh token or access token. Native validates that return and submits its verifier to the broker. Completion is one-use; interception of the custom scheme does not supply the verifier. This is S256 between native and broker, not a claim that Restream implements PKCE.

In broker mode, native Keychain stores only the scoped access bearer, actual granted scopes, expiry, broker session ID and opaque broker credential in a bounded atomic broker-grant record. The service URL is separately saved. Entries are device-bound. Broker sign-in uses separate Keychain entries from personal sign-in. No broker credential is stored in portable projects, repair catalogs or diagnostics. Explicit sign-out first writes a nonsecret local retirement marker, then clears the active broker grant and requests best-effort deletion of that broker session; it does not claim provider-side OAuth revocation. The marker prevents a failed Keychain deletion from reviving the stored grant on relaunch. Failed local cleanup is visible with a Forget Stored Authorization retry action. New grant persistence clears the marker only after its Keychain write succeeds. If all local writes are unavailable, the app reports failed cleanup rather than claiming durable sign-out; repair local storage and retry. Server TTL bounds abandoned attempts (10 minutes) and sessions (30 days).

Field and Studio use the OS user as the local account boundary. A random ID in that user’s app preferences and a device-only Keychain UUID select the storage keys for credentials, retirement markers and the chat recipient. The saved record must match both IDs. Portable projects, network addresses and OAuth client IDs never select a grant. Workspaces for the same local account share an authorization lease. Independent owners have separate leases and refresh tasks. A new deliberate authorization/configuration retires old workspaces before they can accept a held grant, refresh it into the shared Keychain or issue future authenticated requests. A retired workspace cannot erase a replacement grant on sign-out. Normal same-account refresh preserves authority and coalesces. Closing one workspace or choosing Cancel Connection while connecting cancels its work without revoking a healthy workspace's account. Both settings panels expose cancellation before the browser opens and during socket connect/reconnect. Runtime attempt/task fences reject late successful and failed responses.

The broker uses one SQLite-backed Durable Object per attempt/session. It persists callback spend and refresh ownership before external requests. Concurrent refresh callers share the owned rotation. Requests include the digest of the last known access token; after a lost response, the broker returns the already-persisted replacement without reusing its predecessor's rotating provider refresh token. An interrupted/cold rotation requires fresh consent instead of guessing whether a refresh token was spent. Forget/expiry cannot be undone by a held response. All provider traffic uses the fixed official token URL, no redirects, a timeout and bounded JSON. Errors disclose no provider bodies; logs are disabled by default. Public attempt creation has an IP rate limit and no browser POST/CORS grant.

The app refreshes near-expiry credentials before opening a chat socket. Explicit HTTP 429 and 5xx refresh responses preserve the credential. The worker forwards a bounded Retry-After and enforces that deadline for the affected session. The client makes at most three automatic retries with minimum delays of 1, 2 and 4 seconds. A provider delay takes precedence when longer, up to one day. An explicit authorization rejection clears the affected grant. Cancellation, sign-out and replacement invalidate pending callbacks before they can update the feed or credentials.

The first authenticated connection or event identifies the Restream recipient through the [action payload’s userId](https://developers.restream.io/chat/actions). A different recipient cannot publish comments into that session. Replay filtering uses platform and provider message ID, since Restream’s [eventIdentifier can repeat](https://developers.restream.io/chat/events). Reconnect retains the current owner’s bounded history. Signing out or changing owners clears relay history, favorites, queued selections and replay state. Direct readers keep their independent history.

## Concurrent account regression

The reference is [Bloxwap issue 5764](https://github.com/bloxwap/monorepo/issues/5764). Reproduction used synthetic accounts, a local outbound provider and simulated sockets. The status table deliberately excludes request URLs, credentials, account identifiers and comment bodies.

| Step | Before | After |
| --- | --- | --- |
| Begin A, begin B, complete B, then complete A in one native process | B returned 200. The shared authority rejected A locally before HTTP. | Both completions return 200. B stays authorized. |
| Inject provider 503 during A’s refresh, then restore the provider | The pre-fix Bloxwap broker returned 401 twice for A. B returned 200. Stream’s existing worker preserved A, but its native client lost the delay. | Stream reports 503, keeps A’s grant and honors the delay. B can refresh immediately. A retries successfully after cooldown. |
| Hold A’s rotation, refresh B and disconnect A before releasing the response | Tested with separate sessions behind one IP. | B returns 200. A’s late success and subsequent refresh return 401. |

The in-process authority failure alone cannot explain a failure between two separate devices. Production delivery requires two independently authorized accounts receiving distinct comments at the same time. A provider channel warning alone does not establish an OAuth failure.

## Validation


```sh
cd workers/restream-auth
npm ci
npm run typecheck
npm test
npm run build # local dry-run bundle only
# Native, from the repository root, optionally through the shared build-slot helper:
BROKER_BUILD_PATH=/tmp/owned-broker-build zsh apple/scripts/run_restream_broker_harness.zsh
```

The native harness compiles the production Core, Restream controller and Studio chat model with isolated storage and socket fixtures. It exercises interleaved grants, overlapping Twitch and YouTube IDs, both clients reconnecting, late callbacks, bounded refresh retries and owner-specific relaunch in both chat feeds. It exercises state/duplicate/callback/replay checks, opaque-only persistence, coalesced refresh, canceled begin/complete/refresh, failed persistence, two workspaces sharing authority and the unconfigured shipping gate. The workerd tests use a Miniflare-owned outbound provider at the actual HTTPS fetch boundary; no external provider is contacted. They cover confidential exchange location, state/proof/replay, stored refresh rotation, lost-response recovery, concurrent callers, revocation during held refresh and during cached-recovery hashing, expiration, failure redaction, malformed input and persisted interrupted ownership. Parent integration builds qualify macOS/iOS source inclusion.

These commands do not deploy the broker, install the apps, use production secrets, start a broadcast or validate live comment delivery.

Official contracts: [Restream authorization](https://developers.restream.io/authentication/authorize-dialog), [code exchange](https://developers.restream.io/authentication/code-exchange), [refreshing tokens and device/proxy guidance](https://developers.restream.io/authentication/refreshing-tokens). Reviewed 2026-10-22.
