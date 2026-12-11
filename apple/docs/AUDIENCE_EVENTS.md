# Native audience event cards

The chat sidebar separates the existing public decoder's Text, Emotes, Super
Chat, Super Sticker, Membership, Milestone and Gift types. Native event badges
use distinct symbols and bounded local palettes. Ordinary text preserves Unicode
emoji; Twitch's Emotes label requires documented emote fragments. YouTube events
retain their documented public display text. No amount, reaction count, image
URL or additional subscription is inferred from that text.

YouTube's documented `giftEvent` additionally enters the existing Gift filter
and palette with its literal public display text. Gift media/amounts remain
unused and the event is read-only. Reused gift IDs retain the first caption;
combo updates do not replay alerts or update a counter. The
[owned regression receipt](YOUTUBE_GIFT_EVENTS_2026-10-22.json) preserves original
omission, the read-only policy control, an orchestration failure and final proof.

The direct Twitch reader additionally accepts ordinary public subscription
notices: `sub` becomes Membership, `resub` becomes Milestone, and `sub_gift` /
`community_sub_gift` become Gift. Their bounded literal public text uses the
same filters, palettes and explicit alert controls. Anonymous notices do not
retain person identity; shared/unknown notices, additional media and amounts
remain unsupported. The [dated controlled proof](TWITCH_PUBLIC_NOTICES_2026-10-22.json)
checks the actual decoder/manager; it does not qualify a live provider feed or
repeat the earlier Program pixel proof.

Audience Events offers manual alert promotion, off at every session start.
Choose a separate alert slot and a palette for its event type, then use **Stage
Alert** on an accepted event. Explicit **Stage Alert**, page changes, and **Hide**
work in both editing modes: when Direct Live Editing is on they publish to Program
immediately, and when Direct Live Editing is off they edit the staged scene until
**Take** publishes each change. Event arrival, changing
a palette, enabling or disabling promotion, reconnecting, and reloading saved
preferences never publish or replace a card. Normal Text messages cannot become
audience alerts. The existing comment queue and comment slot remain independent.

Cards are native text layers. They include the supported event label, optional
author/platform and the exact provider text. Existing grapheme-safe readable
pagination handles long/Unicode text; each alert page is staged separately. The
original bounded message remains intact. Public brace text is literal and cannot
expand private title tokens. Native paint identities bind taken cards to the
existing optional recording-chat archive. Palettes apply only on the next
deliberate promotion; already staged or Program text keeps its chosen style.

Comment and alert slots share a maximum of sixteen saved IDs. Their sets are
disjoint, and legacy comment-only metadata still loads. Up to seven event palette
choices persist as allowlisted strings in the project-local `audience-styles.json`
(reads stop after 4 KiB plus one rejection byte); saved opt-in and automatic
promotion do not exist. A retired coordinator cannot promote, edit styles or
apply retained UI actions. Actual card
colors/text travel in the ordinary scene document. The existing queue/message
bounds and shared dispatcher/renderer resource limits still apply. Text-only Stage Alert
does not load avatars, stickers, emote graphics, audio, HTML or remote media.
Separate explicit static Twitch tile buttons are described in
[STATIC_TWITCH_EMOTES.md](STATIC_TWITCH_EMOTES.md); they are off by default and
require Take. The separate **Show emote** action displays the same bounded
static artwork in native chat without editing a scene or requiring Take.
Provider removal invalidates future promotion of that message; a deliberately
staged/taken card remains ordinary scene content. A warning directs the operator
to Hide and Take, avoiding an unsolicited output change.

Animated emotes, sticker artwork, reaction feeds and unsupported provider
events are unavailable here. Only the separately enabled static Twitch tile
slice supports provider artwork. This sidebar does not refresh viewer metrics from chat
payloads. Per-destination viewer count pills in the sidebar display only existing
authorized direct-chat or provider-account readings (each with its own provider
label, manual refresh, and freshness/unavailable state); no combined count or
unique-person claim is made across services. Adaptive/animated event media and additional
provider permissions or subscriptions require separate implementation and
qualification.

Local software validation on 2026-10-21 uses
`apple/scripts/run_audience_events_harness.zsh`: shipping public decoder,
coordinator, dispatcher, renderer and project metadata with owned temporary
storage/defaults, nil credentials and refused desktop transport/capture. It
checks actual Program pixels before and after Take, a native PNG and recording
paint identity, literal braces/Unicode, off-by-default guard and explicit
direct-live publication, separate/shared-capacity slots, staged Hide/pages, removed-event refusal,
oversized preference refusal, stale-session fences, and palette reload without
rearming. `run_studio_chat_harness.zsh` checks supported
classification/filter bounds; the direct-chat fixture checks actual public
YouTube event and Twitch emote normalization through the provider adapters.

No authorized live provider feed, real OAuth grant or external audience event
was used. Live ordering/rate/permission acceptance and actual presentation from
authorized test feeds remain open, as do live viewer-reading acceptance and unsupported remote
event media. The Destinations status child now owns cached-count expiry and shows
read timestamps for both Twitch and YouTube; see [PROVIDER_ACCOUNTS.md](PROVIDER_ACCOUNTS.md). The static Twitch tile document records its separate local proofs.
These local proofs do not close #143.
