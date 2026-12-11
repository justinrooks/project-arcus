# Release Notes

## v1.6.0

## Overview
SkyAware 1.6.0 adds optional Winter Impacts forecasts and keeps Today steadier when you return to the app, move, or conditions update.

## Highlights
- Enable Winter Impacts to see relevant winter hazards on Today. Open Winter Outlook for the ongoing forecast, upcoming periods, and individual impacts like snow and ice.
- Winter Outlook distinguishes a forecast of No Impact from unknown impact where coverage is uncertain. Qualifying winter impacts can also appear in Morning Summaries when enabled.
- Today shows small activity dots beside the information still updating. The dots stay static with Reduce Motion. Nearby place-name checks can keep the last resolved name steady, and atmospheric readings stay visible during routine refreshes when they still apply.
- Today reassesses Storm, Severe, and Fire Risk for your latest accepted location using still-valid outlooks. When you return to the app, Today distinguishes local assessments still in progress from unavailable results.
- Today checks for a replacement when the Fire Risk outlook expires while you’re viewing Today and your location is eligible. Local warnings and watches retain priority even when a separate outlook is unavailable.

## v1.5.0

## Overview
SkyAware 1.5.0 expands Outlooks and Map to SPC Days 1–3, adds a weather-awareness Siri Shortcut and pressure-history tools, and improves location recovery, notification navigation, and widget reliability.

## Highlights
- Browse SPC Day 1–3 outlooks and discussions, choose a forecast day on Map, and keep that day selected when moving between Outlooks, details, and Map.
- Map refreshes preserve the legend and unchanged geometry, retain warning polygon holes, and provide more complete accessibility summaries. Delayed initial centering respects Reduce Motion.
- Open NWS notifications without waiting for Home to refresh, and open mesoscale discussion notifications directly to the matching discussion. Mesoscale discussion data and notification preferences use Arcus Signal.
- Use the weather-awareness Siri Shortcut for an accepted local summary, including active-alert coverage. Review retained pressure readings with a chart, observation statistics, location elevation, CSV export, and session restart.
- Recover an unavailable location fix with Today’s “Try Again.” Location sharing keeps the newest queued observation through offline movement and restart, preserves current consent, and resolves targeting codes independently of optional place descriptions. Unchanged complete targeting avoids redundant updates while geographic changes remain eligible promptly.
- Storm Setup keeps progress and timeout states accurate during slow requests. Home and widgets reject stale publications, Combined widgets update for known alert expirations, and Lock Screen risk widgets distinguish unavailable data from quiet conditions.

## Maintenance
Improved refresh lifetimes, background notification handling, privacy declarations, diagnostic coverage, and automated regression validation.

## v1.5.0(290)

## Overview
This build improves location recovery, consent-aware synchronization, and queued upload reliability. It also updates widget alert-expiration handling, Map accessibility, Reduce Motion behavior, and Home refresh lifetimes.

## Highlights
- Today offers “Try Again” when location access is granted but a fix is unavailable, with separate guidance for permission and precision failures. Home resumes automatic updates after location recovery while retaining cached content.
- Foreground and background location observations reach the upload queue independently of weather startup. Pending uploads keep the newest location through offline movement and restart, while scheduled cached-context reuse avoids redundant location requests.
- Authenticated device synchronization preserves current consent through durable revisions. Permission, precision, and sharing transitions prevent reuse of earlier location evidence, and preference changes remain independently queued.
- Combined widgets receive timeline entries for known alert expirations, and Lock Screen risk widgets distinguish unavailable data from accepted quiet conditions.
- Map accessibility summaries include local risk categories, hazard probabilities, and supported conditional intensity. Delayed initial centering respects Reduce Motion, and Local Alerts settles its height after interrupted transitions.
- One-shot location requests finish on timeout or cancellation, foreground streaming recovers across lifecycle transitions, and delayed geographic enrichment cannot replace newer location evidence.
- Background notification receipt keeps its own completion deadline while useful shared ingestion continues. Home reduces repeated projection work, and refresh timers and data-query observers stop with their owners.

## v1.5.0(263)

## Overview
This build improves barometric pressure diagnostics, makes Storm Setup progress and timeout states more accurate during slow requests, and strengthens Home and widget refresh reliability.

## Highlights
- Review retained pressure readings in a chart with observation statistics, location elevation, and CSV export.
- Pressure tendency now uses a rolling observation window, and pressure collection sessions can be restarted.
- Storm Setup stays in an analyzing state while a foreground request is pending and reports its terminal outcome accurately, including when the request times out.
- Home and widgets prevent stale publications from replacing newer accepted state, and superseded Home refresh callers are completed.
- Unit validation now separates regression tests from optional performance measurements and checks result coverage.

## v1.4.0(235)

## Overview
Today, Map, and widgets now share a coordinated visual system in light and dark appearances. Today’s weather and awareness hierarchy, Map controls and legends, and widget layouts have been refreshed while preserving weather meaning and readable content at larger text sizes.

## Highlights
- Today, Map, and widgets use coordinated light and dark surfaces with clearer content hierarchy.
- Today’s Atmospheric Conditions panel presents Air Quality, Visibility, Pressure, Humidity, and Wind; dew point appears with Storm Setup fuel and instability details.
- Today keeps refresh status visible in Current Conditions, and the Map presents active awareness with compact controls and legends.
- Accessibility-size content, awareness controls, and air-quality text are easier to read and understand.
- Cached visibility carries forward through the Home projection schema migration.

## v1.3.0(228)

## Overview
This build improves refresh recovery and restart behavior across alert details, Outlook, hot feeds, Map, WeatherKit, and HTTP cache fallbacks. It keeps accepted risk and outlook content visible when only part of a provider refresh succeeds, and it tightens stale fallback handling before cached network responses can become authoritative.

## Highlights
- Open alert details keep the cached alert visible immediately, then update when a newer accepted revision for the same alert arrives.
- Convective Outlooks preserve an accepted empty Day 1 result after restarting the app.
- Hot-feed, Map, Outlook, and WeatherKit refresh scheduling use durable accepted feed state across app launches, while failed or interrupted attempts remain retry eligible.
- Outlook and risk content remain visible when one SPC provider path fails while another succeeds, and only the failed feed is retried.
- HTTP cache fallbacks now use feed-specific freshness policies for Arcus, NWS, SPC, Storm Setup, and AQI data.
- SPC cache-fallback map batches no longer clear persisted risk data when the fallback is not authoritative.

## v1.3.0(219)

## Overview
This build makes Home, Today, Alerts, Outlook, Storm Setup, and Map presentation more stable during refreshes, failures, location changes, and partial data updates. It also corrects risk-change notification baselines and adds diagnostic and preview coverage for these states.

## Highlights
- Storm Setup details now support a scoped refresh while retaining accepted visible guidance when fresh data is unchanged or unavailable.
- Home promotes accepted weather and risk replacements atomically and retains the last accepted location-scoped content through refresh failures and partial updates.
- Today, Alerts, and Outlook distinguish loading, accepted empty, unavailable, and failed states while keeping useful cached content visible.
- Map replacement reloads preserve the visible scene, selected layer, and camera until replacement data is ready, cancelled, or rejected.
- Risk-change notifications use the active H3 cell and accepted forecast transitions for their comparison baseline.
- Alert lifecycle and omission handling now preserve locally active alerts until their correct terminal boundary or an accepted omission.
- Reduce Motion disables presentation animations, and developer diagnostics include a 15-minute barometric pressure trend view.

## v1.2.0(195)

## Overview
This build adds a minimal foreground activity signal that uses the existing stable installation ID when SkyAware becomes active.

## Highlights
- Foreground activity reporting remains independent of notification and location permissions.
- Failed reports remain eligible for a later foreground retry.

## v1.2.0(193)

## Overview
This update introduces a richer large Local Awareness widget, improves severe-weather language and accessibility across the app, and makes widget and Home refreshes more trustworthy when fresh data cannot be accepted or committed.

## Highlights
- The large Local Awareness widget now shows prioritized active alerts, lifecycle details, truthful overflow counts, Storm and Severe Risk context, and a dedicated quiet state when no local alerts are active.
- Risk labels and alert presentation preserve complete meaning across small, combined, Lock Screen, and large widgets, with severity-aware emphasis and clearer quiet states.
- Widgets prioritize current warnings, watches, and mesoscale discussions for Smart Stack relevance, while stale, unavailable, and quiet states remain neutral.
- Today, Storm Setup, Map, Summary, and Alert Center use clearer severe-weather wording, semantic alert styling, consistent alert chronology, and explicit conditional-intensity guidance.
- Widget refreshes distinguish alert and risk freshness and update after accepted projections and remote alerts.
- Home and widgets now retain previously durable content when persistence cannot confirm a refresh; manual outlook refreshes preserve the last accepted outlook when fresh data fails.
- Arcus alerts and SPC feeds now retain transport and acceptance provenance so non-authoritative fallback responses do not advance canonical feed state.
- On compact iPhone layouts, the map’s hatching explanation now expands inline within the legend; regular-width layouts retain the anchored popover.
- Today support rails and the no-alert rail now handle Dynamic Type with more breathing room and natural text wrapping, including a stacked accessibility layout where needed.
- Widget risk footers use more stable alignment and spacing across large and medium layouts.
- Available medium and large widgets no longer show stale freshness warning text, while fresh timestamps and explicit unavailable states remain visible.

## v1.1.1(142)

## Overview
This update hardens severe-weather ingestion and startup recovery: malformed or incomplete feeds no longer advance canonical state, synchronization outcomes remain explicit, and persistent storage failures become retryable instead of silently switching to empty transient storage.

## Highlights
- Malformed SPC text feeds are rejected before they can update persisted convective outlook or mesoscale state.
- Arcus alert and SPC mesoscale syncs now distinguish accepted, fallback, rejected, failed, and cancelled outcomes.
- Hot-feed projections and freshness advance only after both location-scoped feeds are accepted, while targeted alert refreshes do not replace the coherent location-scoped snapshot.
- Startup now offers retryable recovery when durable storage is unavailable, preserves background scheduling, and defers notification navigation until data is ready.
- Persistent cache files are quarantined only when corruption or incompatibility is confirmed, preserving ambiguous unavailable stores for later recovery.
- Regression coverage was expanded across feed rejection, sync outcomes, coherent hot-feed acceptance, startup recovery, background refresh, notification deferral, and UI smoke paths.

## v1.1.1(137)

## Overview
This build prevents SwiftData launch crashes by moving new installs and updates to an isolated versioned cache, while keeping the app usable with transient storage when persistent data is locked or unavailable.

## Highlights
- New installs and updates now use an isolated versioned SwiftData cache that bypasses incompatible stores from earlier builds.
- If persistent storage cannot open safely, the app continues with a transient in-memory store instead of terminating at launch.
- Background refresh, silent alert processing, and significant-location ingestion recheck protected-data availability, skip persistence work safely when necessary, and preserve future background scheduling.
- Regression coverage now includes the shipped build 113 store path, current-store reopening, locked and corrupt stores, quarantine failures, transient foreground behavior, and persistence-safe background execution.

## v1.1.1(134)

## Overview
This build fixes a launch-time crash by quarantining incompatible SwiftData cache files and reopening a current store when the older cache is present.

## Highlights
- Launch now quarantines incompatible SwiftData cache files and reopens a current store instead of crashing at startup when an older store is present.
- Regression coverage now exercises recovery from the v1.1.0(113) production store fixture, marker-less current stores, quarantine rollback failures, and quarantine retention pruning.

## v1.1.1(131)

## Overview
This build improves Today and Storm Setup stability and accessibility, reduces retained Map work through bounded caching, preserves air-quality data while enrichment completes, and corrects Arcus endpoint paths.

## Highlights
- Today uses a dedicated edge-to-edge resolving surface when no meaningful cached or live content is available, while keeping the tab bar accessible.
- The Today header remains fully expanded while scrolling, and status text wraps at accessibility Dynamic Type sizes while the resolving surface respects Reduce Motion.
- Storm Setup keeps a stable Today section with compact, truthful status states while analysis is pending or unavailable; only fresh guidance opens the detail view.
- Map layer scenes use a bounded two-scene cache, materializing uncached layers on demand and reusing recently selected scenes.
- Air-quality observations persist in the Home projection and carry forward for the selected location while matching fresh enrichment is pending, before fresh data replaces them.
- Arcus API requests use corrected endpoint paths without the redundant `/api` prefix.
- Regression and accessibility coverage was expanded across these Today, Storm Setup, Map, AQI, and Arcus paths.

## Maintenance
- Internal performance measurements, release-readiness documentation, runbooks, and validation ledgers were updated alongside the implementation work.

## v1.1.0(113)

## Overview
This build makes diagnostics and notifications more trustworthy by preventing stale Log Viewer publishes, preserving notification retries after failed scheduling, and blocking false risk-change alerts caused by partial SPC syncs or movement. It also tightens the in-app web viewer so only trusted source content stays embedded.

## Highlights
- Log Viewer now suppresses stale results from superseded or cancelled scans during rapid refreshes and view transitions.
- Trusted source links can still stay in the in-app viewer, while other web destinations now open externally instead of continuing navigation inside SkyAware.
- Failed local notification scheduling no longer consumes morning, meso, or watch occurrences, allowing later retries after transient authorization or scheduling failures.
- Risk-change notifications no longer fire false clear-and-restore transitions when an SPC domain is rejected or temporarily unavailable, or when movement changes the sampled risk without a new qualifying forecast revision.
- Regression coverage was expanded across Log Viewer cancellation and supersession, persisted upload queues, trusted web routing, notification retry and duplicate suppression, SPC sync and projection persistence, Storm Setup ingestion, and risk-change delivery.

## Maintenance
- Weekly audit documentation was refreshed alongside the current validation and release-readiness work.

## v1.1.0(108)

## Overview
This build makes Storm Setup eligibility more precise and hardens recurring background refreshes with bounded work, cooperative cancellation, durable context reuse, and clearer scheduling diagnostics.

## Highlights
- Storm Setup now presents only for active qualifying severe-thunderstorm or tornado watches and warnings.
- Background refresh now applies a shared work deadline and cooperative cancellation across ingestion, retries, optional enrichment, and pending-upload draining.
- Background refresh scheduling and health diagnostics now record lifecycle outcomes and preserve successor scheduling across fallback and authoritative scheduling.
- Background refresh can reuse durable location and NWS region context when the cached context remains valid.
- Regression coverage was expanded across Storm Setup eligibility, background lifecycle and cadence, cancellation, deadline-aware networking, location-context reuse, and ingestion coordination.

## Maintenance
- Background-refresh, Storm Setup, and physical-device validation runbooks and progress ledgers were updated to document the current implementation and remaining validation work.

## v1.1.0(103)

### Overview
This build makes Today more stable during partial refreshes, preserves useful cached warning and air-quality data,
and makes background refresh cancellation and pending-upload work more predictable.

### Highlights
- Today publishes core content earlier and keeps display selection stable while optional enrichment finishes.
- Cached map warnings remain visible when a fresh warning lookup cannot provide a replacement.
- Same-location air-quality data remains visible when an optional refresh has no replacement value.
- Cancelled Today refresh waiters no longer cancel a shared ingestion run needed by other consumers.
- Background refresh now bounds pending-upload work and responds to cancellation before ingestion continues.
- Regression coverage was expanded across Today refresh, ingestion cancellation, background uploads, location side effects, map warnings, AQI preservation, onboarding, and Storm Setup behavior.

### Maintenance
- Today refresh coordination, Home projection commits, upload side effects, and live Arcus dependencies were simplified and made explicit.
- Architecture, performance, physical-device validation, release-readiness, and simulator validation documentation were updated.

## v1.1.0(94)

### Overview
This build preserves polygon holes throughout map rendering and active-risk lookup, so excluded interior areas stay visually and behaviorally excluded. It also keeps older saved polygon data readable and adds broader regression coverage around the geometry path.

### Highlights
- Map overlays now render polygon holes correctly instead of filling them in.
- Active-risk lookup now ignores points that fall inside polygon holes across storm, severe, and fire layers.
- Existing saved polygon records without interior-ring data still decode cleanly.
- Regression coverage was expanded for GeoJSON parsing, polygon mapping, overlay rendering, and active-selection behavior.

## v1.1.0(91)

### Overview
This build adds a branded launch splash overlay, introduces risk-change notifications, coalesces current risk changes into the morning outlook when delivery succeeds, and makes background cadence recovery more reliable.

### Highlights
- The app now shows a branded launch splash overlay at startup.
- Risk-change notifications are now available for accepted risk-profile changes.
- Morning notifications now absorb the current risk-profile change when the summary succeeds, which reduces back-to-back alerts.
- Background refresh cadence now recovers to the evaluated severe-weather state more reliably after failed or interrupted runs.
- Unit coverage was expanded for morning composition, background cadence edge cases, and risk-change notification flows.

### Maintenance
- Supporting runbooks, lesson notes, and weekly audit documentation were updated alongside the feature work.

## v1.1.0(85)

### Overview
This build sharpens fire-risk wording, keeps summary alert state tied more closely to the current location-context snapshot, and rolls up mostly internal code organization and maintenance work.

### Highlights
- Fire-risk presentation now uses clearer wording for the no-risk, elevated, critical, and extreme states, and the quiet title is more explicit.
- Summary now only promotes live mesos and alerts when they match the committed alert snapshot for the current location context, reducing cross-location swaps.

### Maintenance
- The rest of the work is internal maintenance, code organization, and supporting documentation updates.

## v1.1.0(81)

### Overview
This build brings Storm Setup into Today as a dedicated card and detail flow, moves it onto the ArcusCore aggregate path, and tightens refresh behavior so cached guidance and background work behave more predictably.

### Highlights
- Storm Setup now appears on Today as its own summary card with drill-in detail.
- Summary now keeps populated local alerts ahead of model guidance and falls back to Atmospheric Conditions when Storm Setup is unavailable.
- Storm Setup now follows the ArcusCore aggregate path and preserves cached location-scoped guidance until fresher data replaces it.
- Settings now exposes Storm Setup and Detailed Ingredients controls, plus a diagnostic force-display toggle for layout/accessibility checks.
- Air quality refreshes are more narrowly gated, and background refresh now drains pending uploads before unified ingestion starts.
- Regression coverage was expanded for the Storm Setup aggregate path, detail/presentation behavior, background orchestration, AQI decoding, and Summary section ordering.

### Maintenance
- Storm Setup runbooks, migration ledgers, audits, lessons, and project membership were updated to match the implemented behavior.

## v1.0.1(79)

### Overview
This update keeps Home from holding onto stale weather after visible refreshes, reduces repeated work in Alerts and map legend rendering, and makes location authorization timing more consistent.

### Highlights
- Home now clears stale weather on visible refreshes when the refreshed snapshot does not include weather.
- Alerts now reuse precomputed sort order and latest-issued metadata instead of recomputing it during render.
- Map warning legend data is now precomputed once per scene and reused in the map UI and accessibility summary.
- The fire map accessibility hint is now more specific.
- Location authorization waiting now uses `ContinuousClock` with a shorter retry interval.
- Regression coverage was added for nil-weather refreshes, timer refresh weather preservation, precomputed map warning legend access, and location timing behavior.

### Maintenance
- Weekly bug-scan and performance audit notes were updated with the latest validation and handoff notes.

## v1.0.1(75)

### Overview
This build makes Today open with cached content immediately, keeps useful content visible during refresh, and smooths Local Alerts presentation during refresh.

### Highlights
- Today now keeps cached content visible during refresh instead of flashing the resolving surface when useful content already exists.
- Local Alerts refreshes more calmly with provenance-aware display and stabilized transitions.
- Visible weather and section updates stay coherent through refresh completion.
- Deterministic coverage and previews were expanded for cached, stale, degraded, unavailable, partial, light, dark, and Large Dynamic Type states.

### Maintenance
- The Today state-flow runbook and progress ledger were updated with validation notes.

## v1.0.1(72)

### Overview
This build hardens diagnostics and alert handling against legacy payload shapes, while making the APNs device token easier to copy from Settings diagnostics.

### Highlights
- Settings diagnostics now lets you tap the APNs device token to copy it to the clipboard.
- Remote alert revision timestamps now decode more reliably from numeric APNs payload values, including legacy Swift reference-date seconds.
- Legacy `MdDTO` records without `watchProbabilityText` still decode cleanly.
- Regression coverage was added for legacy queued upload payload decoding, remote alert date parsing, and `MdDTO` round-tripping.

### Maintenance
- Weekly audit notes were refreshed with the latest bug, contract-drift, and test-gap findings.

## v1.0.1(71)

### Overview
This update adds an in-app trusted-link viewer, stabilizes SPC map ingest/persistence behavior, refines mesoscale and summary/local-alert presentation, and hardens location upload/preference sync reliability.

### Highlights
- Added a lightweight in-app web content viewer for trusted source links.
- SPC map sync now uses stronger accepted-batch persistence and no-area categorical handling so convective all-clear transitions clean up active risk state correctly.
- GeoJSON ingestion handling was tightened for sparse/no-area SPC map payload transitions.
- Summary and Local Alerts resolve-forward/loading transitions were polished, and local alert row stacking plus mesoscale watch-probability presentation were refined.
- Mesoscale notification copy now uses calmer, user-facing wording with concise threat summaries and improved fallback text.
- Location snapshot/preference upload coordination was hardened around APNs token availability and preference-triggered sync paths.

### Maintenance
- Added a weekly test-gap audit document and moved location-upload hardening docs under `docs/plans`.
- Unit coverage was expanded/tuned for SPC ingest edge cases, mesoscale notification composition, and location upload/preference CI flake scenarios.

## v1.0.1(67)

### Overview
This update adds new widget surfaces, tightens alert-targeting and remote payload parsing behavior, and fixes duplicate Home loads plus location-context reliability.

### Highlights
- Added medium and lock screen widgets to expand available widget layouts.
- Active alert targeting now uses geometry-first matching for geometry-backed alerts, with UGC fallback retained for geometry-less alerts.
- Remote hot-alert APNs parsing now aligns to shared Arcus payload fields with compatibility fallback for legacy keys.
- Home now avoids duplicate load triggers that could cause repeated refresh work.
- Location context handling was fixed to improve refresh-flow reliability.

### Maintenance
- Weekly bug-scan audit documentation was moved to the correct `docs/audits` location.
- Widget snapshot refresh coordinator tests were updated for current behavior.

## v1.0.1(65)

### Overview
This update focuses on internal alert-architecture cleanup and naming consistency, with targeted map refresh flow tightening and test coverage updates to reduce stale-state risk while preserving existing user-facing weather and alert behavior.

### Highlights
- Watch-focused naming in key summary/alert flows has been aligned to alert-focused terminology, including alert detail presentation paths.
- Map refresh flow now cancels superseded reload tasks and relies on active scene transitions for reload orchestration.
- Alert repository and DTO naming were standardized (`WatchRepo`/`WatchRowDTO` to `AlertRepo`/`AlertDTO`) without changing the intended alert data experience.
- Unit coverage was refreshed for alert repo/notification paths, map freshness behavior, home refresh coordination, and widget snapshot refresh behavior.

### Maintenance
- Unused diagnostics/parsing and legacy risk/mesoscale code paths were removed, and dead-code audit documentation was added with older runbooks archived.

## v1.0.0

### Overview
SkyAware 1.0.0 is the first public release of the severe-weather awareness app, bringing together local risk, active alerts, map context, widgets, background refresh, and server-assisted notification support.

### Highlights
- Home now provides a local severe-weather summary with current conditions, storm/severe risk, Fire Weather context, Atmosphere details, active alerts, and outlook context.
- Active watch loading uses the Arcus server alert feed with UGC/H3 matching, while location snapshot uploads use H3/county/fire-zone context instead of raw latitude/longitude.
- Home widgets show storm and severe-risk snapshots and refresh from the same local snapshot pipeline used by the app.
- Map layers now include Fire, categorical, severe, and active-warning overlays with legends, warning layering, feed styling, and severe-risk hatching.
- Home refresh, background refresh, and remote hot-alert handling share a common ingestion path, with cached projections restored while fresh data loads.
- Permission, onboarding, privacy, and degraded-state experiences were tightened so location, notification, and best-effort alert behavior are clearer.

### Maintenance
- Privacy and public project documentation now describe WeatherKit usage and derived location data used for server-assisted notification targeting.
- Alert and location snapshot transport models were consolidated onto ArcusCore shared types.

## v0.1.0(56)

### Overview
This update improves large-text accessibility across key SkyAware screens, especially map controls and summary content.

### Highlights
- Improved Dynamic Type behavior across Summary, Alerts, Outlooks, and map-related surfaces so accessibility text sizes present more readable stacked/vertical layouts.
- Map legend behavior now adapts for larger accessibility text sizes with a compact trigger and sheet presentation flow.
- The map layer picker now uses accessibility-friendly list-style layout behavior for large text scenarios.
- Added unit coverage for adaptive layout policy behavior and layer picker accessibility layout policy decisions.

## v0.1.0(54)

### Overview
This update improves denied-permission handling for location and notifications, and aligns shared alert/location payload models with ArcusCore.

### Highlights
- Summary now shows a dedicated "Location Required" state when location access is denied or restricted, with guidance for restoring local weather and alert context.
- Home/Summary startup now exits location-dependent loading when location access is unavailable instead of continuing without required context.
- Settings notification toggles are now disabled when iOS notification permission is denied, with in-app guidance to re-enable notifications in system settings.
- Notification preference toggles now clear automatically when iOS notification authorization is denied so app settings stay consistent with system permission state.
- Internal alert and location snapshot transport models were consolidated onto ArcusCore shared types, with corresponding test updates.

## v0.1.0(49)

### Overview
This build adds Home widgets for storm and severe-risk snapshots, with refreshed snapshot writes and reload coordination to keep widgets current.

### Highlights
- Add Home widgets (small and large) that surface storm and severe-risk snapshots with tap-through routing into the app.
- Widget snapshots are now generated and persisted during Home refresh, with widget reloads coordinated on refresh and hot-alert events.
- Automated coverage now includes widget snapshot modeling/storage, route URL handling, and freshness formatting.

## v0.1.0(47)

### Overview
This update stabilizes Home/Summary loading transitions, adds clearer location reliability guidance, and repoints the app to the production API host.

### Highlights
- Home and Summary refresh/resolving transitions are smoother, reducing abrupt UI state changes while local data is still loading.
- Summary now includes a location reliability rail with a details sheet and a direct path to open system settings for location-access upgrades.
- Onboarding now includes a dedicated Always Allow upgrade step after While Using authorization to improve background alert reliability.
- The Arcus Signal server base URL now points to `https://api.skyaware.app`.
- Accessibility semantics for the location reliability prompt flow were tightened, and automated coverage was expanded for the updated Home/reliability paths.

## v0.1.0(45)

### Overview
This update adds active warning polygons to the map, improves map overlay/rendering stability, and hardens watch-notification reliability.

### Highlights
- Active warning polygons now flow from alert payloads into persisted map data and render as warning overlays with dedicated styling.
- Warning overlays now appear in the map legend and layer above thematic map content for clearer alert context.
- Map rendering now prioritizes the selected layer first and uses stable overlay identity/revision checks to reduce redraw churn.
- Watch-notification handling now filters non-active watch payloads before persistence and tightens notification behavior/language consistency.
- Automated coverage was expanded for map rendering, watch repo behavior, payload parsing, location handling, and map UI behavior.

### Maintenance
- Warning sample development data has been disabled.

## v0.1.0(42)

### Overview
This update unifies Home ingestion across foreground, background, and remote alert triggers, restores Home from cached projections while fresh data loads, and adds new diagnostics, offline, and summary/alert polish.

### Highlights
- Home now restores from cached local weather, risk, alert, and outlook data while fresh loading completes.
- Foreground, background, and remote hot-alert refreshes now share one ingestion flow for more consistent local updates.
- Opening a remote hot-alert notification now refreshes local alert data and focuses the relevant alert in-app.
- Home now shows an offline token with more context, and Settings adds ingestion diagnostics with projection details and per-lane load timestamps.
- Home summary cards can jump directly to related map layers, Alerts, and Outlooks, with a more compact scrolling summary header.
- Alerts and Outlooks now have clearer overview cards, improved ordering, updated "Weather Alert" wording, and broader motion/interaction polish.

### Maintenance
- Local watch-engine plumbing has been deprecated, and the FB-010 architecture/runbook/progress docs were added for the unified ingestion rollout.

## v0.1.0(38)

### Overview
This update surfaces richer severe-weather context in supported alert views, makes the active alert summary more compact by default, and clarifies onboarding/privacy messaging around best-effort alerts and location-derived notification targeting.

### Highlights
- Supported alerts can now show severe-risk tags for tornado, wind, hail, and flash-flood threat context when the source data includes it.
- Active alert summaries now default to fewer items and let you expand the full list with See all / Show less.
- Condensed alert rows now have cleaner icon alignment.
- Welcome, disclaimer, and permission screens now more clearly explain best-effort severe-weather awareness and official-warning guidance.

### Maintenance
- Privacy and public project documentation now describe WeatherKit usage and derived location data used for server-assisted notification targeting.

## v0.1.0(33)

### Overview
This update makes local refreshes wait for complete area context, adds hot-alert fetching when your location changes in the background, and tightens watch filtering and presentation.

### Highlights
- SkyAware now waits for complete local context before loading location-based risks, alerts, and current conditions.
- Onboarding now follows While Using permission with an Always Allow follow-up request so background alerts can stay current.
- Background location changes now fetch hot mesos/watch data and can send a watch notification when a newly relevant watch is detected.
- Cancelled and inactive Arcus watch payloads are now filtered out before they reach local watch results.
- Updated watches now show the correct "Updated" subtitle in watch details.
- Summary/Home loading now shows clearer progress states while your location and local conditions are being prepared.

### Reliability & Performance
- Duplicate location-scoped Arcus and mesoscale syncs now join in-flight work instead of refetching the same local data.
- Foreground and background ingestion now share the same hot-feed pipeline, while slower SPC feeds are refreshed separately.

### UI / UX
- Onboarding permission copy now explains the Always Allow follow-up request and how location is used to determine local weather alerts.
- Summary loading now presents more detailed status messaging while local context, alerts, and conditions are resolving.

### Tests / QA
- Added regression coverage for deterministic location-context readiness, Home refresh pipeline behavior, watch cancellation/update handling, and background location-change watch notifications.

## v0.1.0(29)

### Overview
This update tightens onboarding and location handoffs, keeps active watches aligned with location changes, and hardens network/cache behavior across foreground and background refreshes.

### Highlights
- Onboarding now waits for the actual location-permission result and APNs token before sending the first location snapshot.
- Foreground and background refresh now reuse recent location snapshots, prefer fresh fixes when available, and skip stale location-dependent work.
- Active watch loading now uses the server alert feed, with UGC/H3 matching so watch results follow location changes more reliably.
- Settings now includes Server Notifications and Send Location to Signal toggles.
- Diagnostics now lets you clear the shared network cache, and Log Viewer shows more of each entry before truncating.
- Location snapshot uploads now include county/fire-zone codes and labels plus subscription status.

### Reliability & Performance
- SPC/NWS/alert networking now uses foreground/background request policies, 429/503 retry handling, Retry-After parsing, 304 cache revalidation, and cached GET fallback after retry exhaustion.
- Foreground refresh now runs independent feed syncs in parallel, and repeated NWS traffic is reduced with filtered active-alert queries, refresh-key quantization, and in-flight/cooldown dedupe.

### UI / UX
- Onboarding permission screens now show progress while waiting for location and notification handoffs.
- Settings now surfaces Server Notifications and Send Location to Signal toggles, and Diagnostics adds cache clearing with longer log entry previews.

### Tests / QA
- Added regression coverage for downloader retry/caching behavior, location snapshot caching, onboarding/APNs token waiting, server-backed watch syncing/filtering, and background cadence freshness rules.

## v0.1.0(25)

### Overview
This update adds an Atmosphere rail in Summary, introduces layered severe-map hatching with matching legend output, and extends notification/location snapshot handling while tightening map freshness and rendering behavior.

### Highlights
- Summary now includes an Atmosphere rail for current atmospheric conditions.
- Severe map overlays now use layered hatch patterns with unified legend swatches for significant intensity levels.
- Morning notifications now include Fire Weather risk context, and additional notification types are enabled.
- Location snapshot push payloads now include installation/region context and use H3 cell identifiers instead of raw latitude/longitude.
- Summary components now use consistent placeholder loading states and updated text casing across key surfaces.
- Settings now hides AI options, fixes the location card width issue, and shows installation/device identifiers for debugging.

### Reliability & Performance
- Map product freshness filtering now excludes stale products from current map output.
- Severe badge threat sorting now picks the highest tornado risk for badge display.
- Map rendering now uses keyed overlay diffing with concurrency-safe hatch layering.
- Location snapshot push logging was added to support diagnostics.

### UI / UX
- Map layer picker and legend presentation were refined for more consistent controls and severe hatch swatch output.
- Summary header card layout was cleaned up.

### Tests / QA
- Added and stabilized tests for location snapshot push behavior, map freshness filtering, and severe overlay rendering behavior.
- Fixed failing unit tests around severe-risk active-selection helpers.

## v0.1.0(22)

### Overview
This update adds WeatherKit conditions plus in-app attribution, expands Fire Weather surfacing, and refreshes major screens with a more consistent visual system while tightening refresh and networking behavior.

### Highlights
- Fire Weather risk is now surfaced in both the map experience and the Summary risk snapshot rail.
- Summary now shows current-location weather conditions (temperature + symbol) from WeatherKit.
- Summary now includes WeatherKit attribution with provider/legal-link presentation.
- Active watch results are now filtered by watch validity window, excluding expired and not-yet-effective watches.
- Summary, Alerts, Outlook, Map, Diagnostics, and Settings screens were refreshed with consistent card/row treatments and corner-radius alignment.
- Map layer picker interactions were hardened to prevent intermittent missed taps.
- Fire, Categorical, and Severe overlays continue to use feed-provided stroke/fill styling with tuned alpha and legend parity.

### Reliability & Performance
- SPC map sync now coalesces overlapping refresh requests to avoid repeated map-product reloads.
- SPC/NWS HTTP handling now uses status-aware errors (including 429/503), Retry-After parsing, shared headers, and cancellation-aware retries.
- Foreground refresh now gates duplicate reruns using elapsed-time and movement-distance thresholds.
- WeatherKit refreshes now follow a minimum-interval policy (with force-refresh bypass) to reduce repeated conditions fetches.
- Convective and mesoscale sync cancellations during interactive refresh are treated as expected flow to reduce false error-noise in logs.

### UI / UX
- Fire Weather now has a dedicated Summary rail with localized severity messaging.
- Dark-mode background layering was restored for clearer contrast across tabs.
- Map layer controls now have improved tap hit areas and overlay stacking behavior.
- Severe overlays now render with explicit severity ordering so higher-severity (including significant tie-cases) appears on top consistently.

### Tests / QA
- Added an XCTest plan and expanded unit coverage for map style metadata, sync coalescing/cooldown, and HTTP status mapping.
- Added Watch repository tests that verify active-watch validity-window filtering.
- Added tests for WeatherKit refresh-policy interval behavior and severe polygon ordering for equal-probability significant overlays.

## v0.1.0(18)

### Overview
This update focuses on map rendering correctness and safer background refresh rescheduling behavior.

### Highlights
- Map overlays now stay in sync more reliably, and the map auto-centers only on the first location fix.
- Categorical outlook polygons now render by severity so higher-risk areas appear above lower-risk areas.
- Background refresh scheduling now replaces pending requests only when the newly requested run is materially earlier.
- If a replacement refresh request fails to submit, the prior scheduled refresh request is restored.

### Reliability & Performance
- Map overlay updates now avoid unnecessary remove/add churn while keeping geometry-synced rendering.
- App refresh replacement now uses a timing threshold to avoid frequent schedule churn.

### UI / UX
- The Map tab now uses a dedicated screen/canvas flow for more stable layer rendering behavior.

### Tests / QA
- Added regression coverage for map polygon ordering/filtering and background scheduler replacement-policy decisions.

## v0.1.0(16)

### Overview
This update focuses on startup flow polish, more reliable location state handling, and safer background cadence decisions during active severe-weather conditions.

### Highlights
- Added a dedicated loading overlay on Home and refined `LoadingView` styling.
- Improved location authorization accuracy by updating `authStatus` directly from authorization callbacks.
- Hardened placemark lookups by preventing overlapping geocode behavior and stale completion regressions.
- Throttled convective outlook syncing to reduce redundant refresh work.
- Fixed a cadence bug where active mesos/watches were ignored, which could delay follow-up background refreshes during higher-risk periods.

### Reliability & Performance
- Reordered SPC product sync flow and introduced an outlook refresh throttle.
- Location provider now uses request-scoped geocoders and guards snapshot recency during geocode completion.
- Background cadence now evaluates real active meso/watch presence before scheduling the next run.

### UI / UX
- Home loading surfaces now present a cleaner, more consistent visual state during data bootstrapping.

### Tests / QA
- Added and expanded unit tests for loading overlay behavior, location provider/manager logic, and outlook throttling.
- Added `BackgroundOrchestratorCadenceTests` to verify short cadence under active meso/watch and long cadence for all-clear.

## v0.1.0(10)

### Overview
This release focuses on watch accuracy and presentation, including how watch time windows are shown and which NWS alert page opens from a watch link.

### Highlights
- Watch notifications now use the watch end time when determining active alerts.
- Watch details and summary rows now display end times with "Ends in" messaging.
- Watch links now open the correct NWS alert page.
- Watch icons are corrected for tornado vs severe thunderstorm watches.

### Background & Notifications
- Watch notification rules now use watch end time to decide active status.

### Data & Repos
- Watch records now use stable VTEC event keys for identity, with message IDs as a fallback.

### UI / UX
- Corrected watch icons and timing labels across alert and summary views.
- Watch detail and summary rows now show end times consistently.
- Watch links now open in the browser with the correct NWS alert page.

### Maintenance
- CI/TestFlight notes automation and script permission fixes.
- Pull request templates added/updated.

## v0.1.0(3)

### Overview
This release establishes the core SkyAware experience: background refresh, alerting, and a full data flow for convective outlooks, mesoscale discussions, and watches. The UI has been reorganized into feature‑based modules with improved summaries, map tooling, and shared components. The infrastructure now includes SwiftData persistence, a refined location pipeline, and extensible notification rules for background tasks.

### Highlights
- End‑to‑end background orchestration for cadence, gating, and notifications.
- Watch, Meso, and Outlook domains wired through repos, providers, and views.
- Map UI enhancements (legend, selector, polygon rendering, centering).
- Reworked summary surfaces with badges and freshness status.
- Testing coverage for key parsing and notification logic.

### Features
- Onboarding flow with permissions guidance.
- Settings for notification toggles and diagnostics entry points.
- Watch detail UI and active alert presentation.
- Mesoscale discussion cards and active alert summary surfacing.
- Convective outlook list/detail view consolidation and summary integration.

### Background & Notifications
- Notification engine architecture (rule → gate → composer → sender).
- Background scheduler and orchestration for periodic refresh.
- Watch notification pipeline aligned with meso and morning behaviors.

### Data & Repos
- SwiftData persistence for outlooks, mesos, and watches.
- NWS provider pipeline (watch/gridpoint/geojson) with parsing utilities.
- SPC provider pipeline and RSS parsing enhancements.

### UI / UX
- Shared SPC product header/footer components.
- Consistent card and list styling across alerts and outlooks.
- Improved map layers and legend presentation.

### Tests / QA
- Unit tests for watch parsing and purge behavior.
- Tests for outlook parsing and repository refresh.
- Notification tests for watch, morning, and meso pipelines.

### Maintenance
- File reorganization into feature‑oriented modules.
- Cleanup of unused code paths and state files.
- Documentation updates and internal tooling notes.
