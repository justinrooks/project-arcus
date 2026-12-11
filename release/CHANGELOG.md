# Changelog

## v1.6.0

<!-- Prepared TestFlight candidate. Public baseline: v1.5.1 (c151345a6fe82c80c5f28cf408125dab87be0729). Evidence through: 7c20672ab899af65f2cceb74695b40748d32cfc9. -->

### Features

- Opt in to Winter Impacts during onboarding or in Settings. Today can highlight locally relevant winter impacts, and Winter Outlook opens to an ongoing forecast when one is available. Browse upcoming periods, see when impacts are expected, and explore individual impacts such as snow, ice, and blowing snow.
<!-- evidence: 418679d, 5934b66, 1389d84, 50ad4ad, 4cb0a28, 71472d0, c460b17, 0e4f1cd -->
- Winter Outlook distinguishes No Impact for eligible locations outside the impact areas of a complete forecast from unknown impact when geographic applicability is uncertain. Individual impacts retain their own timing and severity.
<!-- evidence: 5a8b2d7, 4757b53 -->

### UI / UX

- Today keeps accepted content visible during routine refreshes and shows small, inline activity dots next to the sections still updating. The dots remain static with Reduce Motion, and pull to refresh remains available.
<!-- evidence: 96155e5, e7210c9, 35c1c80, 4e77e02 -->
- Refined transitions for weather, alerts, and winter forecasts on Today. Improved Winter Impacts contrast in light and dark appearance and made different kinds of official weather alerts easier to distinguish.
<!-- evidence: ae97efe, e157d50, 157c1fc, dd20662, 5031078, dad2bf3 -->
- Nearby place-name checks can keep the last resolved name steady on Today and show an inline activity dot instead of briefly replacing it. Atmospheric Conditions keep applicable readings in view during refresh and distinguish cached readings from missing data when offline.
<!-- evidence: c44f1a9, 6b2b497, 7c20672 -->

### Reliability

- Today reassesses Storm and Severe Risk for the latest accepted location using still-valid Day 1 outlooks, including movement within the same local display area. When applicable, it can use downloaded forecasts while location details are still resolving or the app is offline.
<!-- evidence: 2d01378 -->
- When you return to Today, SkyAware can refresh your location even if you have not moved far. During reassessment, Today separates forecasts still being assessed from genuinely unavailable results. When a Winter Impacts assessment is pending, its section can remain visible without implying that old impact details apply.
<!-- evidence: 9e6620a, e6518cb, c9f67a0, abf1f70 -->
- Fire Risk reassesses still-valid outlooks at the accepted point without waiting for unrelated Today updates. If the outlook expires while Today is visible and your location is eligible, SkyAware checks for a replacement without treating the expired forecast as current.
<!-- evidence: 073d9be, a491437, 3753fc2, 4665757, 9b63aa8, 5b7e625, 7c20672 -->
- Active National Weather Service warnings and watches remain eligible to lead Today when a separate outlook read fails.
<!-- evidence: a0d4ed1, c65d0cf -->

### Background & Notifications

- Morning Summaries can include qualifying Winter Impacts when enabled, including a winter-only summary when Storm Prediction Center outlook information is unavailable for that summary.
<!-- evidence: 78eb75b, 4e9782f, d05074b -->

### Maintenance / Cleanup

- Tightened redirect handling for installation registration requests.
<!-- evidence: 5918b21 -->

## v1.5.0

<!-- Prepared TestFlight candidate; public baseline: v1.4.0(236) (afa5ee007ea9d3bacdec8767eaa1c363d05251cd); evidence through: 19be064e8c027e371a99fba7ba24cb9b322a89c0. -->

### UI / UX
- Outlooks and Map now support SPC Days 1–3, with forecast-day selection, day-specific risk scenes, discussion browsing, and navigation that preserves the selected forecast day.
<!-- evidence: 4d5c734, b67368e, ad45a8b, b3545cc, 3b71e42, 9d704f6, d3b99de, c591839, d633fb7, 907a0a8 -->
- Map refreshes now update only affected sources, show update status, keep the legend stable while data refreshes, and avoid rebuilding unchanged geometry; warning polygons retain interior holes and intensity hatching is bounded to the draw region.
<!-- evidence: 6972eb9, 00872b6, 78237f7, b33f8e7, fe865f7 -->
- Barometric pressure diagnostics now chart retained station readings, summarize observation coverage and variability, show location elevation, and export retained samples as CSV.
<!-- evidence: 9fb0091, 6508636, 685b1cc -->
- Pressure tendency now rolls over its observation window correctly and supports restarting a collection session.
<!-- evidence: d28c270 -->
- Today now offers “Try Again” when location access is granted but a fix is unavailable, with separate recovery guidance for permission and precision failures.
<!-- evidence: 6b12d27 -->
- Local Alerts returns to its stable height when an interrupted transition is cancelled and the view reappears.
<!-- evidence: 036b28b -->
- Map accessibility summaries now include applicable local risk categories, hazard probabilities, and supported conditional intensity.
<!-- evidence: 3f52775 -->
- Delayed initial Map centering now respects Reduce Motion.
<!-- evidence: ac714a6 -->

### Background & Notifications
- NWS notification taps can open a cached alert immediately or fetch the requested revision directly, without waiting for Home ingestion; unavailable alerts have an explicit destination.
<!-- evidence: 57ef8ad -->
- Mesoscale discussions and notification preferences now use Arcus Signal as their source, including typed notification links that open the matching discussion; direct SPC mesoscale ingestion has been retired.
<!-- evidence: 4735447, 7aa4a3c, 4e7798e, 0b08c1d, 446d956, 8eb0352, 467f8fd, 828b856 -->
- Eligible foreground and background location observations can reach the durable upload queue independently of Home, geocoding, NWS, and weather-store startup; Always-authorized significant-change monitoring is restored on scene-based launches.
<!-- evidence: f621a52, 376d13e, 864d40f, aa9150b -->
- Pending location uploads retain the newest observation across same-cell updates, offline movement, and restart, while older acknowledgments cannot erase newer pending evidence.
<!-- evidence: 6eae70d, ad12b9a -->
- Scheduled refreshes can retry persisted location uploads when weather startup fails, and reuse of unchanged cached weather context no longer creates redundant location requests; transient enrichment admission failures remain retryable while the process stays alive.
<!-- evidence: a812985, 003f1c1 -->
- Device synchronization uses authenticated installation credentials and durable consent revisions, rechecks current consent before replay, and keeps preference changes separate from location evidence, including opt-out without an APNs token.
<!-- evidence: 95cf973, bd1b965, 9f8b2a6 -->
- Location sharing now requires current precision and consent, rejects evidence captured before a permission or sharing transition, and retains preference-sync intent independently of the location queue.
<!-- evidence: 1390dcb -->
- Combined widgets now receive future timeline entries for known alert expirations, updating alert selection, counts, freshness, and relevance from the accepted snapshot.
<!-- evidence: d2bb0bd -->
- Background remote-notification receipt completes within its own deadline without cancelling useful ingestion shared with other owners or allowing late receipt-only publications.
<!-- evidence: 69bc416 -->
- County, forecast-zone, and fire-zone targeting codes resolve independently of display labels and Home weather startup; incomplete same-cell enrichment remains recoverable after interruption or restart.
<!-- evidence: 9c791bb, 1293d2e, 0ff3791 -->
- Presence uploads preserve subsecond observation ordering, so distinct captures in the same second remain distinguishable and stale results cannot replace newer evidence.
<!-- evidence: 7eab7e8 -->
- Newer observations with unchanged complete targeting follow a 300-second cadence from the latest successful acknowledgment, while geographic changes, partial completion, and pending recovery remain eligible.
<!-- evidence: 19be064 -->

### Siri & Shortcuts
- Weather awareness is available through a Siri Shortcut, using accepted weather snapshots and reporting active-alert coverage with iOS 18-compatible execution behavior.
<!-- evidence: 0ef147a, 1a3ea62, e177585, 7df5407, 233b856, b36c696 -->

### Reliability
- SkyAware can request an App Store review after a successful Today refresh when eligible.
<!-- evidence: bdd73e4 -->
- Storm Setup remains in an analyzing state during slow foreground requests, reports timeout and unavailable outcomes accurately, and returns promptly when a request exceeds its 30-second foreground budget.
<!-- evidence: 2cc6f1e -->
- Home and widgets reject stale snapshot publications, and superseded Home ingestion requests complete their waiting callers.
<!-- evidence: 508d0fd, 8460233 -->
- Home automatically resumes updates after location recovery, preserves cached content while resolving a fix, and refreshes when recovery returns to the previously accepted location.
<!-- evidence: 6907863 -->
- One-shot location requests finish on timeout or cancellation without waiting for another callback, and foreground streaming recovers correctly across interrupted or overlapping lifecycle transitions.
<!-- evidence: 1c63e51, addce8c -->
- Location acceptance validates coordinates, accuracy, timestamp ordering, and geographic identity; delayed placemark and region enrichment preserve the original observation and cannot replace newer geography.
<!-- evidence: b30695b, b5a42cc -->
- Lock Screen risk widgets distinguish missing data from accepted quiet conditions for each risk domain.
<!-- evidence: 55d0e2c -->
- Home avoids repeated projection conversion and unnecessary observation of transient values that do not affect accepted presentation.
<!-- evidence: 1050ec5, 4757a3d -->
- Foreground refresh timers stop with their owners, and hosted data-query observers retire before their temporary stores are released.
<!-- evidence: 1995c2e -->

### Tests / QA
- Expanded deterministic coverage for notification routing, mesoscale reads, SPC Days 1–3 persistence, Map rendering, Siri awareness, pressure diagnostics, Home and widget publication, location chronology, consent, cadence, offline replay, concurrent admissions, and enrichment recovery; regression lanes verify native result coverage separately from optional performance measurements.
<!-- evidence: 57ef8ad, 4735447, 7aa4a3c, 4e7798e, 0b08c1d, 446d956, 8eb0352, 467f8fd, 828b856, 4d5c734, b67368e, ad45a8b, b3545cc, 3b71e42, 9d704f6, d3b99de, c591839, d633fb7, 907a0a8, 6972eb9, c83d137, 00872b6, 234be1f, 78237f7, b33f8e7, fe865f7, bdd73e4, 0ef147a, 1a3ea62, e177585, 7df5407, 233b856, b36c696, 2cc6f1e, 508d0fd, 8460233, 685b1cc, 6508636, 9fb0091, d28c270, 842905f, 056d9c1, 4e62d5e, 82a9ae1, 7d42d5f, 29cbe1d, b30695b, b5a42cc, 1390dcb, 6eae70d, ad12b9a, aa9150b, a812985, 003f1c1, 69bc416, 55d0e2c, d2bb0bd, 6907863, 4ef7ab4, 9c791bb, 1293d2e, 7eab7e8, 0ff3791, 19be064 -->

### Maintenance / Cleanup
- Updated dependencies, privacy declarations, privacy-safe location diagnostics, project test ordering, release and listing documentation, and committed TestFlight tester-note integration.
<!-- evidence: d4fc915, 0d73339, 29cbe1d, 7d42d5f, 056d9c1, 4e62d5e, 1995c2e, 9758fe6, c1f8588, 84dafad, 8ac1fe9, f4699f1, c636f71, e72d452, 4c55392, 6a319c8 -->

## v1.5.0(290)

### UI / UX
- Today now offers “Try Again” when location access is granted but a fix is unavailable, with separate recovery guidance for permission and precision failures.
<!-- evidence: 6b12d27 -->
- Local Alerts returns to its stable height when an interrupted transition is cancelled and the view reappears.
<!-- evidence: 036b28b -->
- Map accessibility summaries now include applicable local risk categories, hazard probabilities, and supported conditional intensity.
<!-- evidence: 3f52775 -->
- Delayed initial Map centering now respects Reduce Motion.
<!-- evidence: ac714a6 -->

### Background & Notifications
- Eligible foreground and background location observations can reach the durable upload queue independently of Home, geocoding, NWS, and weather-store startup; Always-authorized significant-change monitoring is restored on scene-based launches.
<!-- evidence: f621a52, 376d13e, 864d40f, aa9150b -->
- Pending location uploads retain the newest observation across same-cell updates, offline movement, and restart, while older acknowledgments cannot erase newer pending evidence.
<!-- evidence: 6eae70d, ad12b9a -->
- Scheduled refreshes can retry persisted location uploads when weather startup fails, and reuse of unchanged cached weather context no longer creates redundant location requests; transient enrichment admission failures remain retryable while the process stays alive.
<!-- evidence: a812985, 003f1c1 -->
- Device synchronization uses authenticated installation credentials and durable consent revisions, rechecks current consent before replay, and keeps preference changes separate from location evidence, including opt-out without an APNs token.
<!-- evidence: 95cf973, bd1b965, 9f8b2a6 -->
- Location sharing now requires current precision and consent, rejects evidence captured before a permission or sharing transition, and retains preference-sync intent independently of the location queue.
<!-- evidence: 1390dcb -->
- Combined widgets now receive future timeline entries for known alert expirations, updating alert selection, counts, freshness, and relevance from the accepted snapshot.
<!-- evidence: d2bb0bd -->
- Background remote-notification receipt completes within its own deadline without cancelling useful ingestion shared with other owners or allowing late receipt-only publications.
<!-- evidence: 69bc416 -->

### Reliability
- Home automatically resumes updates after location recovery, preserves cached content while resolving a fix, and refreshes when recovery returns to the previously accepted location.
<!-- evidence: 6907863 -->
- One-shot location requests finish on timeout or cancellation without waiting for another callback, and foreground streaming recovers correctly across interrupted or overlapping lifecycle transitions.
<!-- evidence: 1c63e51, addce8c -->
- Location acceptance validates coordinates, accuracy, timestamp ordering, and geographic identity; delayed placemark and region enrichment preserve the original observation and cannot replace newer geography.
<!-- evidence: b30695b, b5a42cc -->
- Lock Screen risk widgets distinguish missing data from accepted quiet conditions for each risk domain.
<!-- evidence: 55d0e2c -->
- Home avoids repeated projection conversion and unnecessary observation of transient values that do not affect accepted presentation.
<!-- evidence: 1050ec5, 4757a3d -->
- Foreground refresh timers stop with their owners, and hosted data-query observers retire before their temporary stores are released.
<!-- evidence: 1995c2e -->

### Tests / QA
- Expanded deterministic coverage for location acceptance, consent and upload recovery, offline replay, concurrent admissions, notification deadlines, widget risk availability and expirations, Home recovery, and alert-detail reconciliation.
<!-- evidence: b30695b, b5a42cc, 1390dcb, 6eae70d, ad12b9a, aa9150b, a812985, 003f1c1, 69bc416, 55d0e2c, d2bb0bd, 6907863, 4ef7ab4 -->

### Maintenance / Cleanup
- Bundled required-reason API declarations in the app privacy manifest and revised the repository privacy-policy review draft to reflect verified data handling.
<!-- evidence: 1995c2e, 9758fe6 -->

## v1.5.0(263)

### UI / UX
- Barometric pressure diagnostics now chart retained station readings, summarize observation coverage and variability, show location elevation, and export retained samples as CSV.
<!-- evidence: 9fb0091, 6508636, 685b1cc -->
- Pressure tendency now rolls over its observation window correctly and supports restarting a collection session.
<!-- evidence: d28c270 -->

### Reliability
- Storm Setup remains in an analyzing state during slow foreground requests, reports timeout and unavailable outcomes accurately, and returns promptly when a request exceeds its 30-second foreground budget.
<!-- evidence: 2cc6f1e -->
- Home and widgets reject stale snapshot publications, and superseded Home ingestion requests complete their waiting callers.
<!-- evidence: 508d0fd, 8460233 -->

### Tests / QA
- Regression coverage was expanded for pressure observations, Storm Setup request outcomes, Home ingestion, and widget snapshot publication; the unit test lane now separates regression checks from opt-in performance measurements and verifies result coverage.
<!-- evidence: 2cc6f1e, 508d0fd, 8460233, 685b1cc, 6508636, 9fb0091, d28c270, 842905f, 056d9c1, 4e62d5e, 82a9ae1, 7d42d5f, 29cbe1d -->

### Maintenance / Cleanup
- Recorded a Build 238 unit CI baseline and classification, and documented the regression and performance lane contracts.
<!-- evidence: 29cbe1d, 7d42d5f, 056d9c1, 4e62d5e -->

## v1.4.0(235)

### UI / UX
- Today, Map, and widgets now share a clearer content hierarchy, with refreshed awareness cards, compact Map controls and legends, and coordinated widget layouts.
<!-- evidence: 4d4e9ef -->
- Light and dark appearances now use a coordinated surface system across Today, Map, and widgets while keeping native floating controls distinct from weather content.
<!-- evidence: 4d4e9ef -->
- Today now presents Air Quality, Visibility, Pressure, Humidity, and Wind in an adaptive panel, keeps refresh status in Current Conditions, and places dew point with Storm Setup fuel and instability details.
<!-- evidence: 4d4e9ef -->
- Today, Map, and widgets improve readability at accessibility text sizes, with clearer awareness control semantics and more legible air-quality text.
<!-- evidence: 4d4e9ef -->

### Reliability
- Cached WeatherKit visibility now carries forward through the Home projection schema migration.
<!-- evidence: 4d4e9ef -->

### Maintenance / Cleanup
- Removed unused presentation helpers after the redesign established the active shared surface system.
<!-- evidence: 4d4e9ef -->

## v1.3.0(228)

### UI / UX
- Open alert details now keep the initially opened cached alert visible, then update when a newer accepted revision for the same alert arrives.
<!-- evidence: 66e0899 -->
- Convective Outlooks now preserve an accepted empty Day 1 result after restarting the app.
<!-- evidence: fced60b -->

### Background & Notifications
- Hot-feed, Map, Outlook, and WeatherKit refresh scheduling now use durable accepted feed state across app launches, while interrupted or failed attempts remain eligible for retry.
<!-- evidence: b25ebd3, c1ff35d, d382aee -->

### Reliability
- Outlook and risk content remain visible when one SPC provider path fails while another succeeds, and only the failed feed is retried.
<!-- evidence: a16f854 -->
- HTTP cache fallbacks now use feed-specific freshness policies for Arcus, NWS, SPC, Storm Setup, and AQI data, rejecting stale, missing-date, or future-date fallbacks before they can become authoritative.
<!-- evidence: a44fcc0 -->
- SPC cache-fallback map batches no longer clear persisted risk data when the fallback is not authoritative.
<!-- evidence: a44fcc0 -->

### Tests / QA
- Regression coverage now covers Outlook accepted-empty persistence, open alert-detail revision reconciliation, durable refresh scheduling for hot feeds, Map, Outlook, and WeatherKit, HTTP fallback freshness policies, SPC map fallback retention, and partial-provider cache retention.
<!-- evidence: fced60b, 66e0899, b25ebd3, c1ff35d, d382aee, a44fcc0, a16f854 -->

### Maintenance / Cleanup
- Release metadata, build-number project settings, and App Store listing documentation were refreshed for this build.
<!-- evidence: dbdad80, f4a64f8 -->

## v1.3.0(219)

### UI / UX
- Storm Setup details now support a scoped refresh for the accepted location while retaining visible guidance when the refresh has no change or fails.
<!-- evidence: 577f77b -->
- Map reloads now preserve the accepted scene, selected layer, and camera while replacement data is loading, cancelled, or rejected; accepted feed generations still trigger a refresh.
<!-- evidence: 82578ff, 1b45489 -->
- Today, Alerts, and Outlook presentation now distinguish loading, accepted empty, unavailable, and failed states, while cached content remains visible and refresh progress stays calm.
<!-- evidence: ae56433, d5fe719 -->
- Reduce Motion now disables the app's presentation animations instead of substituting near-zero-duration animations.
<!-- evidence: 0a1781a -->

### Background & Notifications
- Risk-change notification baselines now follow the active H3 cell and accepted forecast transitions, so location changes and newer accepted forecasts are evaluated without foreground ingestion consuming the notification baseline.
<!-- evidence: a42dc2e -->

### Reliability
- Home now derives core weather and risk content from one accepted, location-scoped visible revision, promotes replacements atomically, and keeps the last accepted revision through refresh failures and partial updates.
<!-- evidence: 978ea69, 2bb0fc8, a5e2f3d, afbb9ea -->
- Home projection retention now protects the active and newest display-ready projections, keeps a bounded recent history, and cleans up stale rows after resolved location changes.
<!-- evidence: cf57285 -->
- Alert activity now ends at the earliest terminal boundary, and empty or partial live alert collections no longer remove locally active alerts without accepted omission semantics.
<!-- evidence: 66595d8, 1478d23 -->

### Tests / QA
- Regression coverage now covers static widget snapshot preservation, alert lifecycle and omission handling, risk-change notification baselines, scoped Storm Setup refresh, accepted map generations and replacement reloads, atomic Home presentation, projection retention, refresh recovery, semantic loading states, and restrained motion.
<!-- evidence: 914c7d1, 66595d8, 1478d23, a42dc2e, 577f77b, 82578ff, 978ea69, 2bb0fc8, a5e2f3d, afbb9ea, cf57285, ae56433, d5fe719, 1b45489, 0a1781a -->
- Added an interactive Summary preview matrix for cold start, warm cache, refresh, failed refresh, accepted empty, and location change states, backed by the production presentation contract.
<!-- evidence: db5d427 -->

### Maintenance / Cleanup
- Developer diagnostics now include a 15-minute barometric pressure trend view.
<!-- evidence: 4c609dd -->

## v1.2.0(195)
### Reliability
- SkyAware now reports a minimal foreground activity signal when it becomes active, using its stable installation ID without depending on notification or location permissions; failed reports remain eligible for a later foreground retry.
<!-- evidence: 7b8664a -->

### Tests / QA
- Added focused coverage for foreground activity lifecycle reporting, retry behavior, minimal request shape, and foreground networking policy.
<!-- evidence: 7b8664a -->

## v1.2.0(193)
### UI / UX
- The new large Local Awareness widget presents prioritized active alerts with clear lifecycle details, truthful overflow counts, and Storm and Severe Risk context; it also provides a dedicated quiet state when no local alerts are active.
<!-- evidence: 5b9cb13, c7ef991, d4caa07, e1f743b, 0b50c08, e7f883d -->
- Widget risk labels and alert presentation now preserve complete risk meaning across small, combined, Lock Screen, and large widgets, with severity-aware emphasis and more legible quiet states.
<!-- evidence: 5543fb8, aa17c29, 85c2b44, 84ea560, 7f24452 -->
- Widgets now prioritize current warnings, watches, and mesoscale discussions for Smart Stack relevance while keeping stale, unavailable, and quiet states neutral.
<!-- evidence: 614201c -->
- Today, Storm Setup, Map, Summary, and Alert Center now use clearer severe-weather wording, semantic alert styling, consistent alert chronology, and an explicit conditional-intensity treatment.
<!-- evidence: f263431, e4be2d2, 5e21ce4, 937fc3a, 9658826, 3e6d3ed -->
- On compact iPhone layouts, the map’s hatching explanation expands inline within the legend while regular-width layouts retain the anchored popover.
<!-- evidence: 2fa5431 -->
- Today support rails and the no-alert rail now provide Dynamic Type-aware spacing and wrapping, with a stacked accessibility layout where needed to keep essential copy readable.
<!-- evidence: 82cfb7f, 77b2ac7 -->
- Widget risk footers now use more stable alignment and spacing across large and medium layouts.
<!-- evidence: dca5737, 6f2b6c1 -->

### Reliability
- Widget refreshes now distinguish alert and risk freshness, use accepted source dates for risk freshness, and update promptly after accepted projections and remote alerts.
<!-- evidence: 265d44f -->
- Home and widgets now publish only the projection record that was successfully committed; when persistence cannot confirm a refresh, previously durable content and air-quality data remain visible.
<!-- evidence: 4ba84de, c701a2f, 4ca545e -->
- Manual convective-outlook refreshes preserve the last accepted outlook and report failure when fresh data is rejected, unavailable, or cannot be read; map and outlook feeds also refresh independently.
<!-- evidence: 93c23d2, 782ab7b, 9a5ac89 -->
- Arcus alerts and SPC text and map feeds now retain transport and acceptance provenance, preventing non-authoritative fallback responses from advancing canonical feed state.
<!-- evidence: d587fc6, e705b3b, 19f1393 -->
- Available medium and large widgets no longer show stale freshness warning text, while fresh timestamps and explicit unavailable states remain visible.
<!-- evidence: 3abd3ac -->

### Tests / QA
- Regression coverage was expanded for widget presentation, accessibility, freshness, relevance, durable projection publication, feed acceptance, and refresh recovery paths.
<!-- evidence: e7f883d, 265d44f, 3abd3ac, 4ba84de, c701a2f, 93c23d2, e705b3b, 19f1393 -->

## v1.1.1(142)

### Reliability
- Malformed SPC text feeds are rejected before they can update persisted convective outlook or mesoscale state.
<!-- evidence: 8195aa15 -->
- Arcus alert and SPC mesoscale syncs now report accepted, fallback, rejected, failed, or cancelled outcomes so ingestion can preserve state and retry appropriately.
<!-- evidence: bd186f9d -->
- Hot-feed projections and freshness advance only after both location-scoped Arcus and mesoscale feeds are accepted; targeted alert refreshes do not replace coherent location-scoped data.
<!-- evidence: b43fc969 -->
- Startup now defers persistence-dependent services when durable storage is unavailable, offers retryable recovery, preserves background scheduling, and defers notification navigation until data is ready.
<!-- evidence: 0d1d5a53, 31a91679 -->
- Persistent cache files are quarantined only with confirmed corruption or incompatibility evidence, preserving ambiguous unavailable stores for later recovery.
<!-- evidence: 1c6a4292, 0d1d5a53 -->

### Tests / QA
- Regression coverage was expanded for malformed feed rejection, typed sync outcomes, coherent hot-feed acceptance, startup recovery, background refresh, notification deferral, and UI smoke paths.
<!-- evidence: 8195aa15, bd186f9d, b43fc969, 31a91679 -->

## v1.1.1(137)

### Reliability
- New installs and updates now use an isolated versioned SwiftData cache, bypassing incompatible stores from earlier builds; if persistent storage cannot open safely, the app continues with a transient in-memory store instead of terminating at launch.
<!-- evidence: 79592aea -->
- Background refresh, silent alert processing, and significant-location ingestion now recheck protected-data availability before persistence work, skip safely while storage is unavailable, and preserve future background scheduling.
<!-- evidence: 79592aea -->

### Tests / QA
- Regression coverage now exercises the shipped build 113 store path, current-store reopening, locked and corrupt stores, quarantine failures, transient foreground behavior, and persistence-safe background execution.
<!-- evidence: 79592aea -->

## v1.1.1(134)

### Reliability
- Launch now quarantines incompatible SwiftData cache files and reopens a current store instead of crashing at startup when an older store is present.
<!-- evidence: d3c8f5c2 -->

### Tests / QA
- Regression coverage now exercises recovery from the v1.1.0(113) production store fixture, marker-less current stores, quarantine rollback failures, and quarantine retention pruning.
<!-- evidence: d3c8f5c2 -->

## v1.1.1(131)

### UI / UX
- Today now uses a dedicated edge-to-edge resolving surface when no meaningful cached or live content is available, while keeping the tab bar accessible.
<!-- evidence: b489e0ff -->
- The Today header remains fully expanded while scrolling instead of condensing and restyling during the scroll.
<!-- evidence: 083c3e72 -->
- Storm Setup now keeps a stable Today section with compact, truthful status states while analysis is pending or unavailable, and only fresh guidance opens the detail view.
<!-- evidence: c615608c, e81eaf39, 00331d44 -->
- Today status text now wraps at accessibility Dynamic Type sizes, and the resolving surface respects Reduce Motion.
<!-- evidence: 32ef32fa -->

### Reliability
- Map layer scenes now use a bounded two-scene cache, materializing uncached layers on demand and reusing recently selected scenes.
<!-- evidence: 4d57fed5 -->
- Air-quality observations now persist in the Home projection and carry forward for the selected location while matching fresh enrichment is pending, before fresh data replaces them.
<!-- evidence: ebb330b1, b5f13c23, 1e96953f -->
- Arcus API requests now use corrected endpoint paths without the redundant `/api` prefix.
<!-- evidence: 03e5a674 -->

### Tests / QA
- Regression and accessibility coverage was expanded for Today resolving and header behavior, Storm Setup state transitions and accessibility, Map scene caching, AQI persistence and cache-forward behavior, Arcus endpoint paths, and related projection boundaries.
<!-- evidence: b489e0ff, 18421274, 083c3e72, 32ef32fa, f4a784e4, 4d57fed5, 03e5a674, ebb330b1, b5f13c23, 1e96953f, c615608c, e81eaf39, 00331d44 -->

### Maintenance / Cleanup
- Internal performance measurements, release-readiness documentation, runbooks, and validation ledgers were updated alongside the implementation work.
<!-- evidence: 18421274, f4a784e4, c615608c, e81eaf39, 00331d44 -->

## v1.1.0(113)

### UI / UX
- Log Viewer now suppresses stale results from superseded or cancelled scans during rapid refreshes and view transitions.
<!-- evidence: 5985b91d -->
- Trusted-source web links can still stay in the in-app viewer, but other web destinations now open externally instead of continuing navigation inside SkyAware.
<!-- evidence: e0d61412 -->

### Reliability
- Failed local notification scheduling no longer consumes morning, meso, or watch occurrences, allowing later retries after transient authorization or scheduling failures.
<!-- evidence: f222fdff -->
- Risk-change notifications no longer fire false clear-and-restore transitions when an SPC domain is rejected or temporarily unavailable, or when movement changes the sampled risk without a new qualifying forecast revision.
<!-- evidence: 56fa92a4 -->

### Tests / QA
- Regression coverage was expanded for Log Viewer cancellation and supersession, persisted upload-queue storage, trusted web-routing policy, notification retry and duplicate suppression, SPC sync and projection persistence, Storm Setup ingestion, and risk-change delivery.
<!-- evidence: 5985b91d, f222fdff, e0d61412, 56fa92a4 -->

### Maintenance / Cleanup
- Weekly audit documentation was refreshed alongside the current validation and release-readiness work.
<!-- evidence: 5985b91d, 56fa92a4 -->

## v1.1.0(108)

### UI / UX
- Storm Setup now presents only for active qualifying severe-thunderstorm or tornado watches and warnings, while preserving a diagnostic force-display path for development checks.
<!-- evidence: c82bbfe5 -->

### Reliability
- Background refresh now applies a shared work deadline and cooperative cancellation across ingestion, retries, optional enrichment, and pending-upload draining.
<!-- evidence: a4f3b2cd -->
- Background refresh scheduling and health diagnostics now record lifecycle outcomes and preserve successor scheduling across fallback and authoritative scheduling.
<!-- evidence: a4f3b2cd -->
- Background refresh can reuse durable location and NWS region context, avoiding unnecessary location-dependent work when the cached context remains valid.
<!-- evidence: a4f3b2cd -->

### Tests / QA
- Regression coverage was expanded for Storm Setup alert eligibility and refresh behavior, background lifecycle and cadence, cancellation, deadline-aware networking, location-context reuse, and ingestion coordination.
<!-- evidence: c82bbfe5, a4f3b2cd -->

### Maintenance / Cleanup
- Background-refresh, Storm Setup, and physical-device validation runbooks and progress ledgers were updated to document the current implementation and remaining validation work.
<!-- evidence: c82bbfe5, a4f3b2cd -->

## v1.1.0(103)

### UI / UX
- Today now publishes core content earlier and centralizes display selection so useful content remains stable while optional enrichment finishes.
<!-- evidence: 0697e440, 30dd1c29 -->

### Reliability
- Map warning overlays keep their cached warnings when a fresh warning lookup is unavailable or fails.
<!-- evidence: 919a54f4 -->
- Air-quality data for the same location remains visible when an optional refresh has no replacement value.
<!-- evidence: b0897ee7 -->
- Cancelled Today refresh waiters no longer cancel a shared ingestion run needed by other consumers.
<!-- evidence: c2564a71, cc9364f6 -->
- Background refresh bounds pending-upload work and responds to cancellation before continuing with ingestion.
<!-- evidence: 4055dbc8, 56b7b036 -->

### Tests / QA
- Regression coverage was expanded for Today publication and presentation state, ingestion waiter cancellation and coalescing, background cadence and upload draining, location side effects, map warnings, AQI preservation, onboarding, and Storm Setup behavior.
<!-- evidence: 919a54f4, b0897ee7, cc9364f6, c2564a71, 4055dbc8, 56b7b036, eea7e124, dee50eae, b9792467, 30dd1c29, e10ba66b -->

### Maintenance / Cleanup
- Today refresh coordination, Home projection commits, upload side effects, and live Arcus dependencies were simplified and made explicit.
<!-- evidence: eea7e124, dee50eae, b9792467, 1576654d, e10ba66b -->
- Architecture, performance, physical-device validation, release-readiness, and simulator validation documentation were updated for the current build.
<!-- evidence: 81273f77, 3320572a, 4f42d528, 7a7f9206, dc09dca1 -->

## v1.1.0(94)

### UI / UX
- Map overlays now preserve polygon holes instead of filling them in, so excluded interior areas render correctly on the map.
<!-- evidence: 8bf056f7 -->

### Reliability
- Active-risk lookup now respects polygon holes across storm, severe, and fire layers, so points inside a hole no longer count as active risk.
<!-- evidence: 8bf056f7 -->
- Older saved polygon records without interior-ring data still decode cleanly as empty holes.
<!-- evidence: 8bf056f7 -->

### Tests / QA
- Regression coverage was expanded for GeoJSON parsing, polygon mapping, overlay rendering, and active-selection behavior across hole and non-hole cases.
<!-- evidence: 8bf056f7 -->

## v1.1.0(91)

### UI / UX
- Added a branded launch splash overlay and static launch assets so the app shows a custom startup screen instead of the generated launch storyboard.
<!-- evidence: 367b1678 -->

### Background & Notifications
- Risk-change notifications now carry accepted risk-profile changes through home ingestion and deliver them when users opt in.
<!-- evidence: 05f814bc -->
- Morning notifications now absorb a current risk-profile change when the summary sends successfully, reducing back-to-back alerts while keeping the standalone risk-change path when morning delivery fails.
<!-- evidence: def3ba51 -->

### Reliability
- Background refresh cadence now follows the evaluated severe-weather state more reliably, with scheduling and recovery returning to the correct 20, 40, or 60 minute band after failed or interrupted runs.
<!-- evidence: 0149fc9d -->

### Tests / QA
- Expanded unit coverage for morning composition, background cadence edge cases, and risk-change notification flows.
<!-- evidence: def3ba51, 0149fc9d, 05f814bc -->

### Maintenance / Cleanup
- Updated supporting runbooks, lesson notes, and weekly audit documentation for the notification and splash work.
<!-- evidence: 05f814bc, def3ba51, 367b1678 -->

## v1.1.0(85)

### UI / UX
- Fire-risk presentation now uses clearer wording for the no-risk, elevated, critical, and extreme states, and the quiet title now reads "No Elevated Fire Risk".
<!-- evidence: 3bc13be1, b94102be -->

### Reliability
- Summary now only promotes live mesos and alerts when they match the committed alert snapshot for the current location context, reducing cross-location swaps.
<!-- evidence: 3bc13be1 -->

### Tests / QA
- Regression coverage was refreshed around the refactored home, summary, map, storm setup, location upload, and widget paths, plus the updated fire-risk copy.
<!-- evidence: 3bc13be1, 9c4ddd98, b94102be -->

### Maintenance / Cleanup
- Internal maintenance (details not available from commit history).
<!-- evidence: 3bc13be1, 5cfa3956 -->

## v1.1.0(81)

### UI / UX
- Storm Setup now appears on Today as a dedicated summary card with drill-in detail, and Summary now routes populated local alerts ahead of model guidance while keeping Atmospheric Conditions as the fallback when Storm Setup is unavailable.
<!-- evidence: 727bc71a, 6296b7ec, dac2b3fb, a9d60c15, 31395e6a, 1083e993, 8a44e36e, 3440f821, 079b8e5a -->
- Settings now exposes Storm Setup and Detailed Ingredients controls, with diagnostics support to force the Storm Setup card for layout and accessibility checks.
<!-- evidence: 1083e993, 8a44e36e, 3440f821 -->

### Reliability
- Storm Setup now uses the ArcusCore aggregate response end-to-end, persists location-scoped cached guidance in SwiftData, and only replaces it with fresher data for the same location.
<!-- evidence: 448cde5d, 465adf23, 3feedcb2, 8c1cb914, 29c6bbb6, d5e80f58, 12163fbb, 0d42897e -->
- Air quality refreshes are now gated more narrowly, and background refresh drains pending uploads before unified ingestion starts so queued location and preference work still flushes on background runs.
<!-- evidence: e9474ed8, f238d2b8, 12163fbb, bef36e00, 7cd1b6ac, 0d42897e, 079b8e5a -->

### Tests / QA
- Added focused regression coverage for the Storm Setup aggregate path, detail/presentation behavior, background orchestration, AQI decoding, and Summary section ordering.
<!-- evidence: 1a3565ef, e4972fe2, e74c8533, 382153ab, 53982796, 6296b7ec, 1a3565ef, 079b8e5a -->

### Maintenance / Cleanup
- Updated the Storm Setup runbooks, migration ledgers, audits, lessons, and project membership so the current build and handoff notes stay aligned with the implemented behavior.
<!-- evidence: 08e765bc, 7280d9d8, ad187a62, 382153ab, 53982796, 6296b7ec -->

## v1.0.1(79)

### UI / UX
- Home now clears stale weather on visible refreshes when the refreshed snapshot does not include weather, so old conditions do not linger on the Today surface.
<!-- evidence: e54ae26 -->
- Alerts now precompute sorted alert and mesoscale presentation data, including latest-issued metadata, instead of repeating that work during render.
<!-- evidence: e54ae26 -->
- Map warning legend data is now precomputed once per scene and reused by both the map UI and accessibility summary, and the fire-map hint now says "fire risk map."
<!-- evidence: 6e5327e -->

### Reliability
- Location authorization waiting now uses `ContinuousClock` with a shorter retry interval to make timing-sensitive authorization flows more consistent.
<!-- evidence: 6e5327e -->

### Tests / QA
- Added regression coverage for nil-weather visible refreshes, timer refresh weather preservation, precomputed map warning legend access, and location timing behavior; shared UI-test launch state is reset before each run.
<!-- evidence: e54ae26, 6e5327e -->

### Maintenance / Cleanup
- Updated the weekly bug-scan and performance audit notes with the latest validation and handoff notes.
<!-- evidence: e54ae26, 6e5327e -->

## v1.0.1(75)

### UI / UX
- Today now renders cached content immediately and keeps useful content visible during refresh, avoiding loading-flash theater on the landing surface.
<!-- evidence: 38a0b29 -->
- Local Alerts stays calmer during refresh with provenance-aware presentation and stabilized card transitions.
<!-- evidence: 38a0b29 -->

### Reliability
- Cached refreshes preserve visible weather and complete their section updates coherently before refresh finishes.
<!-- evidence: 38a0b29 -->

### Tests / QA
- Added deterministic coverage and previews for Today and Local Alerts state-flow behavior across cached, stale, degraded, unavailable, partial, light, dark, and Large Dynamic Type states.
<!-- evidence: 38a0b29 -->

### Maintenance / Cleanup
- Updated the Today state-flow runbook and progress ledger with validation and handoff notes.
<!-- evidence: 38a0b29 -->

## v1.0.1(72)

### UI / UX
- Make the APNs device token in Settings diagnostics tappable so it copies to the clipboard.
<!-- evidence: 384fcb0 -->

### Reliability
- Harden remote alert revision-date parsing so numeric APNs payload values decode correctly, including legacy Swift reference-date seconds.
<!-- evidence: 384fcb0 -->
- Preserve compatibility when decoding legacy `MdDTO` payloads that omit `watchProbabilityText`.
<!-- evidence: 384fcb0 -->

### Tests / QA
- Add regression coverage for legacy queued upload payload decoding, remote alert date parsing, and `MdDTO` round-tripping.
<!-- evidence: 384fcb0 -->

### Maintenance / Cleanup
- Refresh the weekly audit notes with the latest bug, contract-drift, and test-gap findings.
<!-- evidence: 384fcb0 -->

## v1.0.1(71)

### Features
- Add a lightweight in-app web content viewer for trusted source links.
<!-- evidence: 8f1f272 -->

### Data & Repos
- Harden SPC map sync acceptance so coherent batches persist atomically and no-area categorical GeometryCollection updates clear active convective risk state correctly.
<!-- evidence: 2c7ffc7, 7f9daa9 -->
- Improve GeoJSON ingest stability for SPC map products to better handle sparse/no-area payload transitions.
<!-- evidence: 37f6ed0 -->

### UI / UX
- Polish Summary and Local Alerts resolve-forward/loading transitions to reduce abrupt state changes while local context is resolving.
<!-- evidence: 9739122 -->
- Fix local alert summary row stacking behavior and mesoscale watch-probability presentation in user-facing surfaces.
<!-- evidence: 48ddf85, c7d521b, 2c4aab8 -->
- Update mesoscale notification copy to calmer, user-facing wording with concise threat summaries and improved fallback text.
<!-- evidence: 5291e27, 2c4aab8 -->

### Reliability
- Harden location snapshot and preference-sync upload behavior, including queueing/coalescing around APNs token availability and preference-triggered sync paths.
<!-- evidence: 9927882 -->

### Tests / QA
- Expand and tune unit coverage for SPC map ingestion edge cases, mesoscale notification composition, and location upload/preference CI flake scenarios.
<!-- evidence: 2c7ffc7, 37f6ed0, 5291e27, 2c4aab8, 896678e, 7d1d1ea -->

### Maintenance / Cleanup
- Add weekly test-gap audit documentation and move location-upload hardening docs under `docs/plans`.
<!-- evidence: 88504dc, 1948ca9 -->

## v1.0.1(67)

### Features
- Add medium and lock screen widgets to expand widget surfaces beyond existing Home widget sizes.
<!-- evidence: 6bd9fdb, 94db622 -->

### Data & Repos
- Enforce geometry-first active alert targeting so geometry-backed alerts require H3 cell matches, while geometry-less alerts retain UGC fallback matching.
<!-- evidence: 9c08b13 -->
- Align remote hot-alert APNs payload parsing to shared Arcus payload fields with legacy-key fallback for compatibility.
<!-- evidence: 9c08b13 -->

### UI / UX
- Fix duplicate Home screen load triggers to reduce repeated refresh work during normal app use.
<!-- evidence: a0234db -->

### Reliability
- Fix location context handling in `LocationSession` to prevent incorrect location-context state during refresh flows.
<!-- evidence: 58272f4 -->

### Tests / QA
- Update widget snapshot refresh coordinator unit coverage to match current snapshot-refresh behavior.
<!-- evidence: b45edb6 -->

### Maintenance / Cleanup
- Correct weekly bug-scan audit document file placement under `docs/audits`.
<!-- evidence: cc9ae97 -->

## v1.0.1(65)

### UI / UX
- Rename watch-centric labels and detail flows to alert-centric naming across Summary and Alert surfaces, including watch detail presentation via the alert detail route.
<!-- evidence: b5d15fe -->
- Refine map screen reload behavior by canceling superseded reload tasks and triggering reload from active scene transitions to reduce stale map-refresh state.
<!-- evidence: b5d15fe -->

### Data & Repos
- Rename watch-oriented repository and DTO surfaces to alert-oriented equivalents (`WatchRepo`/`WatchRowDTO` to `AlertRepo`/`AlertDTO`) while preserving existing alert data behavior.
<!-- evidence: b5d15fe -->

### Tests / QA
- Update and expand unit coverage around renamed alert repository/notification paths, map freshness logic, home refresh coordination, and widget snapshot refresh flows.
<!-- evidence: b5d15fe -->

### Maintenance / Cleanup
- Remove unused diagnostics, parsing, and legacy risk/mesoscale code paths; archive older runbooks/progress docs; and add dead-code audit documentation.
<!-- evidence: b5d15fe -->

## v1.0.0

### Features
- Add Home widgets that surface storm and severe-risk snapshots with tap-through routing into the app.
<!-- evidence: 90a0399 -->
- Add WeatherKit-backed current conditions, Fire Weather context, and an Atmosphere rail to the Summary experience.
<!-- evidence: 4392ead, fd86cd1, 3324c60, 691f147 -->
- Add Fire, categorical, severe, and active-warning map overlays with legends, feed-provided styling, warning layering, and severe-risk hatching.
<!-- evidence: 751d110, d217663, 761c5c1, 9cc559f, eb5fa50 -->

### Background & Notifications
- Route foreground, background, and remote-alert refresh triggers through a shared Home ingestion flow so cached Home data, location-based updates, and alert-driven refreshes stay in sync.
<!-- evidence: d841412, 55af4bd, e4f7a6d, 245c01b, 49a0ca4, e5e8bdb, a30739b, 59b7c71, 54e542e -->
- Move active watch loading to the Arcus server alert feed with UGC/H3 matching, so local watch results follow location changes more reliably.
<!-- evidence: e47120d, b2fbafb -->
- Add server-assisted location snapshot uploads using installation metadata, H3 cells, county/fire-zone context, labels, and subscription status instead of raw latitude/longitude.
<!-- evidence: 61332e6, f947263, 3be4303, 6d8e50a, 0872620 -->
- Improve notification permission handling by disabling notification preference toggles when iOS notification permission is denied and clearing local notification preferences when authorization is unavailable.
<!-- evidence: 62c3ae0 -->

### Data & Repos
- Persist location-scoped Home projections in SwiftData and restore cached local weather, risks, alerts, and outlook data while fresh loads complete.
<!-- evidence: c8461ad, 11d7db5 -->
- Filter inactive, cancelled, expired, and not-yet-effective watch payloads before they reach local active-alert results.
<!-- evidence: b9d3c2d, 3f1a46c, d217663 -->
- Point app server traffic to `https://api.skyaware.app` as the Arcus Signal base URL.
<!-- evidence: d27f65f -->

### UI / UX
- Redesign Summary, Alerts, Outlook, Map, Diagnostics, and Settings surfaces with consistent card/row styling, dark-mode background layering, and glass-style treatments.
<!-- evidence: 70cda47, b3b2d1c, 771da07, d38bfbd, f87b268 -->
- Improve Home/Summary loading, degraded, offline, and location-unavailable states so the app preserves useful cached data without pretending uncertainty does not exist.
<!-- evidence: 27f7904, bffc873, 53d0024, 85d9ef1 -->
- Add a location reliability rail and onboarding Always Allow step to explain background alert reliability and guide users toward stronger location permissions.
<!-- evidence: 27f7904, 007e00d -->
- Refresh onboarding, disclaimer, privacy, and permission copy to explain best-effort severe-weather awareness, official-warning guidance, and derived location data used for notification targeting.
<!-- evidence: 67445d9 -->

### Tests / QA
- Expand automated coverage for Home ingestion, cached projections, remote hot-alert handling, location readiness, watch filtering, notification permission behavior, widgets, and map rendering.
<!-- evidence: 21936aa, 1b27db0, 2698085, 36c7811, d841412, 11d7db5, 245c01b, 8361968, 6cee659, 64c3a6d, 3870865, b9d3c2d, 90a0399, d217663, 62c3ae0 -->

### Maintenance / Cleanup
- Update privacy and public project documentation to describe WeatherKit usage and derived location data used for server-assisted notification targeting.
<!-- evidence: 67445d9, d921c9d -->
- Consolidate alert and location snapshot transport models onto ArcusCore shared types to reduce duplicate model definitions in app code.
<!-- evidence: 2d198a0, db21c16 -->

## v0.1.0(56)

### UI / UX
- Improve Dynamic Type support across Summary, Alerts, Outlooks, and map surfaces so large accessibility text sizes use more readable stacked/vertical layouts.
<!-- evidence: 66395ee, 599dfba -->
- Adapt map legend presentation for accessibility text sizes by switching from inline legend rows to a compact legend trigger with sheet presentation.
<!-- evidence: 66395ee, 599dfba -->
- Update the map layer picker for large text accessibility with list-style option rows and adjusted control visibility/layout.
<!-- evidence: f6f91f6, 0d998d1 -->

### Tests / QA
- Add unit coverage for adaptive layout policy decisions (legend mode and accessibility layout behavior) and layer-picker accessibility layout policy.
<!-- evidence: 599dfba -->

## v0.1.0(54)

### UI / UX
- Show a dedicated "Location Required" status in Summary when iOS location access is denied/restricted, with guidance to enable location for local risk, alerts, and weather.
<!-- evidence: 85d9ef1 -->
- Stop location-dependent Home/Summary startup work when location access is unavailable, preventing stalled loading against missing context.
<!-- evidence: 85d9ef1 -->
- Disable notification preference toggles in Settings when iOS notification permission is denied, and show guidance to re-enable notifications in system settings.
<!-- evidence: 62c3ae0 -->

### Background & Notifications
- Automatically clear local notification preference toggles when iOS notification authorization is denied so in-app settings match system-level permission state.
<!-- evidence: 62c3ae0 -->

### Tests / QA
- Update unit tests for location snapshot payload field mapping after ArcusCore payload alignment (`county`/`zone` naming).
<!-- evidence: db21c16 -->

### Maintenance / Cleanup
- Consolidate alert and location snapshot transport models onto ArcusCore shared types to reduce duplicate model definitions in app code.
<!-- evidence: 2d198a0, db21c16 -->

## v0.1.0(49)

### UI / UX
- Add Home widgets (small and large) that surface storm and severe-risk snapshots with tap-through routing into the app.
<!-- evidence: 90a0399 -->

### Background & Notifications
- Generate and persist widget snapshots during Home refresh, and coordinate widget reloads on refresh and hot-alert events.
<!-- evidence: 90a0399 -->

### Tests / QA
- Add unit coverage for widget snapshot modeling/storage, route URL handling, and freshness formatting.
<!-- evidence: 90a0399 -->

## v0.1.0(47)

### Data & Repos
- Point app server traffic to `https://api.skyaware.app` as the Arcus Signal base URL.
<!-- evidence: d27f65f -->

### UI / UX
- Stabilize Home and Summary loading/resolving transitions to reduce abrupt state changes while local data is still syncing.
<!-- evidence: 27f7904 -->
- Add a location reliability rail in Summary with an explanation sheet and one-tap path to system settings for upgrading location access.
<!-- evidence: 27f7904 -->
- Expand onboarding with a dedicated "Always Allow" upgrade step so users can improve background alert reliability after granting While Using access.
<!-- evidence: 27f7904 -->
- Improve accessibility semantics for the location reliability prompt flow so UI automation and assistive tech can target the rail and status row correctly.
<!-- evidence: 887566d -->

### Tests / QA
- Update unit and UI coverage around Home refresh transitions and the location reliability rail flow, including forced-rail UI test mode.
<!-- evidence: 27f7904, 887566d -->

## v0.1.0(45)

### Background & Notifications
- Improve notification reliability by filtering non-active watch payloads before persistence and tightening watch-notification behavior/language consistency.
<!-- evidence: d217663 -->

### Data & Repos
- Add warning geometry support from alert payload models through persistence/querying so active warning polygons can be rendered on the map.
<!-- evidence: d217663 -->

### UI / UX
- Add warning map overlays with warning-specific styling, map-legend support, and warning layering above thematic overlays.
<!-- evidence: d217663 -->
- Shift map rendering to selected-layer-first materialization with stable overlay identity/revision handling to reduce unnecessary redraw churn.
<!-- evidence: d217663 -->

### Tests / QA
- Expand automated coverage for map rendering, watch repository behavior, payload parsing, location handling, and UI map behavior; update the shared test plan.
<!-- evidence: d217663 -->

### Maintenance / Cleanup
- Disable bundled warning sample data used during map warning development.
<!-- evidence: 3f71515 -->

## v0.1.0(42)

### Background & Notifications
- Route foreground, background, and remote-alert refresh triggers through a shared Home ingestion flow so cached Home data, location-based updates, and alert-driven refreshes stay in sync.
<!-- evidence: d841412, 55af4bd, e4f7a6d, 245c01b, 49a0ca4, e5e8bdb, a30739b, 59b7c71, 54e542e -->
- Refresh local alert data when a remote hot-alert notification is received or opened, and focus the relevant alert after opening the notification.
<!-- evidence: 245c01b, 59b7c71, 54e542e -->

### Data & Repos
- Persist location-scoped Home projections in SwiftData and restore the Home experience from cached local weather, risks, alerts, and outlook data while fresh loads complete.
<!-- evidence: c8461ad, 11d7db5 -->

### UI / UX
- Show an offline token on Home with an explanation popover, and add ingestion diagnostics in Settings with projection context plus lane-by-lane load timestamps.
<!-- evidence: bffc873, 53d0024, e76160b -->
- Let Home summary cards jump directly to relevant map layers, Alerts, and Outlooks, and make the summary header condense into a tighter compact state while you scroll.
<!-- evidence: 48e8525, e76160b -->
- Refresh Alerts and Outlook surfaces with clearer overview cards, better ordering, updated "Weather Alert" wording, broader warning-title styling, and reduce-motion-aware interaction polish across loading, summary, alerts, and map views.
<!-- evidence: 5652410, 48e8525, e76160b, 9718bc6, 21936aa -->

### Tests / QA
- Expand regression coverage for home-ingestion coordination, cached Home projection persistence, remote hot-alert handling, ingestion diagnostics, location refresh edge cases, and Xcode Cloud timing-sensitive pipeline tests.
<!-- evidence: 21936aa, 1b27db0, 2698085, 36c7811, d841412, 11d7db5, 245c01b, 53d0024, a30739b, 59b7c71, 54e542e -->

### Maintenance / Cleanup
- Deprecate local watch-engine plumbing and add FB-010 architecture, runbook, and progress docs for the unified ingestion rollout.
<!-- evidence: 294cdbb, c8461ad, d841412, 11d7db5, 55af4bd, e4f7a6d, 245c01b, 53d0024 -->

## v0.1.0(38)

### UI / UX
- Surface severe-risk tags in supported alert rows, summary rows, and detail screens, including tornado, wind, hail, and flash-flood threat context when the source data provides it.
<!-- evidence: d109e5c -->
- Show fewer items by default in the active alert summary, add a See all / Show less control, and clean up alert icon alignment in the condensed rows.
<!-- evidence: d109e5c, be9cf9d -->
- Refresh the welcome, disclaimer, and permission screens to better explain best-effort severe-weather awareness, official-warning guidance, and derived location data used for notification targeting.
<!-- evidence: 67445d9 -->

### Maintenance / Cleanup
- Update the privacy policy and public project documentation to describe WeatherKit usage plus derived location data used for server-assisted notification targeting.
<!-- evidence: 67445d9, d921c9d -->

## v0.1.0(33)

### Background & Notifications
- Resolve a complete local location context before running onboarding, foreground, and background location-based refreshes or uploads, so local alerts and conditions wait for county/fire-zone metadata instead of raw coordinates alone.
<!-- evidence: 007e00d -->
- Ask for Always Allow after While Using during onboarding so background alerts can stay current.
<!-- evidence: 007e00d -->
- Fetch hot mesos/watch feeds on background location changes and send a one-time local notification when a newly relevant watch appears.
<!-- evidence: 1bb0289 -->

### Data & Repos
- Filter cancelled and non-active Arcus watch payloads before persisting them, so inactive watches do not appear in local results.
<!-- evidence: b9d3c2d -->

### UI / UX
- Update onboarding permission copy to explain the Always Allow follow-up request and that location is used to determine local weather alerts.
<!-- evidence: 007e00d -->
- Show clearer Summary/Home loading states while SkyAware prepares location context, local risks, alerts, and current conditions.
<!-- evidence: 007e00d, 12386d6, 4fb9697 -->
- Label updated watches correctly in the detail view even when Arcus message-type formatting varies.
<!-- evidence: b9d3c2d -->

### Infra / Parsing
- Coalesce duplicate location-scoped Arcus and mesoscale syncs so repeated refreshes join in-flight work instead of refetching the same local feeds.
<!-- evidence: 8f77ca5 -->
- Split foreground/background ingestion into shared hot-feed and slower-feed refresh paths so mesos/watch updates stay current without forcing every SPC feed to re-run on each location change.
<!-- evidence: de3548b, 7a16313, 9b08893, 1bb0289 -->

### Tests / QA
- Add regression coverage for deterministic location-context readiness, Home refresh pipeline behavior, watch cancellation/update handling, and background location-change watch notifications.
<!-- evidence: 8361968, 6cee659, 64c3a6d, 3870865, b9d3c2d, 1bb0289 -->

### Maintenance / Cleanup
- Refactor Home refresh orchestration and watch persistence helpers into shared pipeline/support types, and refresh repository documentation for the new flow.
<!-- evidence: de3548b, 33dbcbd, bbfdeca, c29bb04 -->

## v0.1.0(29)

### Background & Notifications
- Wait for the actual location-permission result and APNs token before sending the first location snapshot during onboarding.
<!-- evidence: e47120d -->
- Reuse recent location snapshots across cold starts, prefer a fresh fix for background runs, and skip stale location-dependent work.
<!-- evidence: 1798c83, e47120d -->
- Include county/fire-zone codes and labels plus subscription status in location snapshot uploads to the server.
<!-- evidence: 0872620 -->

### Data & Repos
- Move active watch loading to the server alert feed and match watches by both UGC zones and H3 cells so alert results follow location changes more reliably.
<!-- evidence: e47120d, b2fbafb -->

### UI / UX
- Add Server Notifications and Send Location to Signal toggles in Settings.
<!-- evidence: 1798c83, 0872620 -->
- Add a Diagnostics cache-clear action and show more of each log entry before truncating lines in Log Viewer.
<!-- evidence: 1798c83, b2fbafb -->
- Show onboarding progress states while waiting for location and notification permission handoffs.
<!-- evidence: e47120d -->

### Infra / Parsing
- Harden SPC/NWS/alert networking with foreground/background request policies, 429/503 retry handling, Retry-After parsing, 304 cache revalidation, and cached GET fallback after retry exhaustion.
<!-- evidence: 1798c83 -->
- Parallelize independent foreground feed syncs and reduce repeated NWS traffic with filtered active-alert queries, refresh-key quantization, and in-flight/cooldown dedupe.
<!-- evidence: 1798c83 -->

### Tests / QA
- Add regression coverage for downloader retry/caching behavior, location snapshot caching, onboarding/APNs token waiting, server-backed watch syncing/filtering, and background cadence freshness rules.
<!-- evidence: 1798c83, 0872620, e47120d, b2fbafb -->

## v0.1.0(25)

### Features
- Add an Atmosphere rail to Summary that surfaces current atmospheric conditions.
<!-- evidence: 3324c60, 691f147 -->
- Add layered severe-risk hatch overlays and matching legend swatches to distinguish significant intensity levels on the map.
<!-- evidence: 761c5c1, 9cc559f, eb5fa50 -->

### Background & Notifications
- Add location snapshot push plumbing with installation and region context, and switch payloads from raw latitude/longitude to H3 cell identifiers.
<!-- evidence: 61332e6, f947263, 3be4303, 6d8e50a -->
- Enable additional notification types and include Fire Weather risk in morning notifications.
<!-- evidence: c972860, e0c00be -->

### Data & Repos
- Fix map product freshness filtering so outdated map data is not treated as current.
<!-- evidence: b57d41c -->
- Fix severe badge threat sorting so the highest tornado risk is selected for badge output.
<!-- evidence: 0b06f02 -->

### UI / UX
- Make Summary components consistent and use placeholder content while loading.
<!-- evidence: 016c8ab -->
- Hide AI settings, fix the Settings location card width bug, and surface installation/device identifiers in Settings for debugging.
<!-- evidence: 535622d, 61332e6 -->
- Normalize text casing across Summary, Outlook, Meso, and diagnostics surfaces.
<!-- evidence: 0ef93db -->
- Refine map layer picker/legend presentation and unify severe hatch legend swatches.
<!-- evidence: e6dbb10, eb5fa50 -->

### Infra / Parsing
- Improve map rendering with keyed overlay diffing and concurrency-safe hatch layering.
<!-- evidence: fce30a6, 6e3da7a -->

### Tests / QA
- Add and stabilize tests for location snapshot push behavior, map freshness filtering, and severe overlay rendering behavior.
<!-- evidence: cecd695, b57d41c, fce30a6, 761c5c1, eb5fa50 -->
- Fix failing unit tests around severe-risk active-selection helpers.
<!-- evidence: 0b406cc -->

### Maintenance / Cleanup
- Add location snapshot push logging for diagnostics.
<!-- evidence: 6772c75 -->
- Clean up Summary header card layout.
<!-- evidence: b90fecd -->

## v0.1.0(22)

### Features
- Add Fire Weather risk support for SPC wind/RH products, including a dedicated Fire map layer and legend coverage.
<!-- evidence: 751d110 -->
- Add a Fire Weather rail to the Summary risk snapshot with localized risk labels and messaging.
<!-- evidence: fd86cd1 -->
- Add WeatherKit-backed current conditions to the Summary header, including temperature and condition symbol for the current location.
<!-- evidence: 4392ead -->
- Add WeatherKit attribution to Summary so provider branding and legal-link attribution are shown in-app.
<!-- evidence: 0be9d92 -->

### Background & Notifications
- Include Fire Weather zones when evaluating local alert inclusion.
<!-- evidence: 751d110 -->
- Reduce duplicate foreground refresh churn by requiring either elapsed time or location-distance thresholds before re-running refresh work.
<!-- evidence: f87b268 -->
- Throttle WeatherKit refreshes to a policy-driven minimum interval (with force-refresh bypass) to reduce repeated current-conditions fetches.
<!-- evidence: 0be9d92 -->

### Data & Repos
- Fix overlapping SPC map sync ownership so concurrent refresh paths join in-flight work instead of triggering repeated map-product loads.
<!-- evidence: 751d110 -->
- Filter active watches by validity window so expired and not-yet-effective watches are excluded from active results.
<!-- evidence: 3f1a46c -->
- Keep severe-risk deduping keyed by threat type + outlook key so different products at the same threat type do not overwrite each other.
<!-- evidence: 0be9d92 -->

### UI / UX
- Apply feed-provided stroke/fill styling to Fire, Categorical, and Severe polygons, with alpha-tuned overlays for map readability and legend parity.
<!-- evidence: 751d110 -->
- Redesign Summary, Alerts, Outlook, Map, Diagnostics, and Settings surfaces with consistent card/row styling and glass-style treatments.
<!-- evidence: 70cda47, b3b2d1c, 771da07, d38bfbd -->
- Fix intermittent map layer picker button taps by improving hit testing and overlay layering.
<!-- evidence: de88978 -->
- Restore dark-mode background layering and improve visual consistency across tabs.
<!-- evidence: f87b268 -->
- Standardize corner radii across cards, chips, and related surfaces.
<!-- evidence: 13ba38a -->
- Render severe polygons in explicit severity order (including SIGN tie-handling) so higher-severity shading stays visually on top; align legend ordering with that model.
<!-- evidence: 0be9d92 -->

### Infra / Parsing
- Standardize SPC/NWS HTTP handling with status-aware errors (including 429/503), Retry-After parsing, shared request headers, and cancellation-aware retries.
<!-- evidence: 751d110 -->
- Treat cancelled convective/meso sync passes as expected control flow and log them at notice level instead of error.
<!-- evidence: 0be9d92 -->

### Tests / QA
- Add an XCTest plan and expand unit coverage for map style metadata propagation, sync coalescing/cooldown behavior, and network client status mapping.
<!-- evidence: 751d110 -->
- Add Watch repository active-state tests to verify validity-window filtering.
<!-- evidence: 3f1a46c -->
- Add unit coverage for WeatherKit refresh-policy interval behavior and severe map polygon ordering when significant and non-significant probabilities tie.
<!-- evidence: 0be9d92 -->

### Maintenance / Cleanup
- Update release documentation and engineering journal entries for this cycle.
<!-- evidence: 751d110, 876c813, 4392ead -->
- Add architecture notes for a server-backed timely notifications strategy.
<!-- evidence: 0be9d92 -->

## v0.1.0(18)

### UI / UX
- Update the Map tab to use a dedicated screen/canvas flow that keeps overlays in sync by geometry and auto-centers only on the first location fix.
<!-- evidence: 35a47a2 -->
- Fix categorical outlook layering so higher-severity risk polygons render above lower-severity polygons.
<!-- evidence: 35a47a2 -->

### Background & Refresh
- Change app refresh scheduling to replace a pending request only when the new run time is materially earlier, and restore the previous request if replacement submission fails.
<!-- evidence: 35a47a2 -->

### Tests / QA
- Add regression tests for map polygon ordering/filtering and for background scheduler replacement-policy thresholds.
<!-- evidence: 35a47a2 -->

## v0.1.0(16)

### Background & Refresh
- Reorder SPC product syncing and add throttling for convective outlook refreshes to reduce redundant update churn.
<!-- evidence: 5f1326f -->
- Fix background cadence evaluation to use live active meso/watch state (instead of hardcoded false flags), so hazardous conditions correctly tighten refresh interval.

### Location & Authorization
- Update location `authStatus` directly from authorization callbacks so permission state stays accurate.
<!-- evidence: 2be882f -->
- Improve placemark resolution reliability with request-scoped geocoders, coordinate-consistent snapshots, and stale-result protection.
<!-- evidence: b54881e -->

### UI / UX
- Add a Home loading overlay and restyle `LoadingView` to better match the app visual language.
<!-- evidence: 0b7de41, 742e6cb -->

### Tests / QA
- Add unit coverage for loading overlay state, location provider/manager behavior, and convective outlook throttling.
<!-- evidence: 0b7de41, e9c8d10, 5f1326f -->
- Add `BackgroundOrchestratorCadenceTests` to lock cadence behavior for active meso/watch vs all-clear scenarios.

### Maintenance / Cleanup
- Update repository agent instructions.
<!-- evidence: 61e3933 -->

## v0.1.0(10)

### Background & Notifications
- Use watch end time when determining active watch notifications.
<!-- evidence: 26cf27d -->

### Data & Repos
- Use VTEC event keys as stable watch IDs (falling back to message IDs when unavailable).
<!-- evidence: 4e447b2 -->

### UI / UX
- Fix watch icon styling for tornado vs severe thunderstorm watches across alert surfaces.
<!-- evidence: 61703e5 -->
- Show watch end times in watch details and summary rows, with "Ends in" copy for time remaining.
<!-- evidence: 61703e5 -->
- Watch alert links now open the correct NWS alert page; footer label reads "Open in browser."
<!-- evidence: 1129370 -->

### Tests / QA
- Update watch notification and purge tests for watch end-time handling and message ID support.
<!-- evidence: 26cf27d, 1129370 -->

### Maintenance / Cleanup
- Add CI/TestFlight notes automation assets and fix CI post-build script permissions.
<!-- evidence: 12bfca3, a1380bd -->
- Add and update pull request templates.
<!-- evidence: a93a766, 707dea4 -->

## v0.1.0(3)

### Features
- Background scheduling and notification pipeline for morning summaries, meso alerts, and watches.
- Watch domain model, repo, DTO wiring, and watch detail UI.
- Mesoscale discussion flow including detail cards, active alerts, and map integration.
- Convective outlook domain + views, including detail screens and summary integration.
- Onboarding flow with permissions handling and settings integration.
- Diagnostics views and background health tracking.

### Background & Notifications
- Full background orchestration for refresh, cadence, gating, and notification sending.
- Notification rule/gate/composer/engine architecture with interfaces and providers.
- Background watch refresh support and settings-driven toggles.

### Data & Repos
- Repos for SPC and NWS data, including SwiftData persistence for outlooks/mesos/watches.
- NWS provider and parsing infrastructure (watch/gridpoint/geojson).
- Location pipeline with throttling, caching, and background updates.

### UI / UX
- Summary view redesign and componentization; improved badges and freshness display.
- Map enhancements: legends, layer selector, polygon styling, and centering improvements.
- Shared SPC header/footer components and consistent card styling.
- Color system refresh for risk and alert visuals.

### Infra / Parsing
- SPC RSS parsing and regex parsing updates for outlooks, mesos, and watches.
- HTTP downloader refactors, caching, and error consolidation.
- Interface segregation for SPC provider operations and cleanup routines.

### Tests / QA
- Unit tests for outlook parsing, watch parsing, watch repo purge, and notification rules.
- Mocks for providers to support previews and testability.

### Maintenance / Cleanup
- Large-scale file reorganization, protocol renaming, and refactors across features.
- Removal of unused files, state files, and CocoaPods.
- Updated docs, notes, and agent instructions.
