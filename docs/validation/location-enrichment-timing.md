# Location enrichment timing — LOC-16 / #878

The production policy remains immediate durable H3 admission and best-effort dispatch. No 250 ms or 500 ms dispatch holdback is implemented. NWS identifiers are resolved independently of reverse geocoding, Home, and weather-store initialization. The targeting provider does not request optional zone labels because its consumers do not use late label results. County, forecast-zone, and fire-zone identifiers must all be nonempty for a complete targeting signature; missing identifiers produce a partial signature rather than invented codes. The existing resolver still requires county and fire metadata for weather context, while the process-owned presence path can retain partial metadata.

## Diagnostic boundaries

In macOS Console, select the signed development device and SkyAware, enable info messages, and filter `Enrichment trace=`. The trace ID is random and ephemeral. Only one current observation is retained in memory, and supersession discards its correlation state. No coordinates, H3/UGC codes, capture timestamps, installation identifiers, or diagnostic history are emitted or persisted by these events. NWS logs identify endpoint categories rather than coordinate-bearing paths.

All `elapsed_ms` values use a monotonic clock starting at provider acceptance, after validity/H3 derivation and before snapshot publication. They measure application processing, scheduling, persistence, and network time as applicable. They are not capture-age measurements. `source` becomes the foreground/background admission source at `admission_started`; earlier events may show `unknown`.

| Stage | Meaning |
| --- | --- |
| `accepted` | Canonical observation accepted; H3 already derived |
| `admission_started` | Process-owned admission starts, before durable retention |
| `points_started` | Shared NWS lookup begins for this exact observation |
| `points_http_completed` | HTTP response received; `network` reports `live`, `localCache`, `cacheRevalidated304`, or `cacheFallback` from the existing transport |
| `codes_ready` | Points response decoded; `shape` is `complete`, `partial`, or `h3_only` |
| `outbox_retained` | Existing outbox save succeeded for the indicated shape |
| `post_started` | Actual prepared payload enters the HTTP POST; shape reflects that payload, including late outbox upgrades |
| `signal_accepted` | Signal returned a validated `accepted` acknowledgment for that actual payload |
| `points_failed` / `points_cancelled` | Resolution ended without usable points metadata |
| `upload_failed` / `upload_cancelled` | Prepared location upload did not yield an accepted acknowledgment |

`live` is the transport's classification, not proof of origin recomputation or bypassing intermediary caches. Coalesced consumers and repeated resolution of the same completed observation do not create extra points events. Source failures remain retryable on subsequent eligible foreground activation. Relaunch can retry from the existing accepted snapshot and durable outbox mechanisms. No execution after suspension or force-quit is guaranteed.

Traces superseded by movement, process exit, or relaunch are censored. Acknowledgments after supersession may remain visible in existing `Presence stage=` logs but cannot be correlated with this single-current-observation trace. Count them as missing/censored, never as fast successes. An outbox retention event alone does not establish a transmitted payload or server acceptance.

## Quick device recipe

1. Validate Signal #414 compatibility in the intended development environment before interpreting partial-to-complete upload outcomes. Use a signed development build and the normal sharing/authorization settings; do not change production endpoints or consent to manufacture results.
2. Start Console capture before launch. Collect separate cold-launch and warm-foreground samples on Wi-Fi and cellular. Preserve normal admission cadence; use legitimate accepted fixes rather than repeatedly forcing identical timestamps. Record build, device/OS, network, sample count, and test context alongside the logs.
3. Where feasible, collect eligible Always-authorized significant-change background samples. Include missing execution opportunities, cancellations, failures, and incomplete signatures. Do not count arbitrary background launches as location callbacks.
4. For each trace, record points start/completion, complete `codes_ready`, complete `outbox_retained`, every actual `post_started` shape, and validated `signal_accepted` shapes. Report cold/warm and foreground/background separately; compute median/p90/p95 and counts within 250/500 ms only from correlated observations, alongside failures and censored counts.
5. For each candidate window W (250 ms and 500 ms), use complete **durable** readiness R, not HTTP response time alone. A trace is a candidate for avoiding a separate H3-only POST only when R <= W, an H3-only POST actually started, and a later complete POST for that same trace was accepted. Record codes-ready-to-retained overhead, actual POST count, and failure/tail cases. Report the potential reduction as a counterfactual upper bound: this build does not implement a scheduler that proves the reduction.
6. Compare those counts with total eligible traces and actual H3-only/partial/complete POSTs and accepted outcomes. A complete payload already sent first contributes zero duplicates avoided. A completed HTTP GET without a later accepted complete upload contributes zero verified avoided duplicates. Retain missing/censored samples in the denominator and disclose why they cannot be scored.

## Evidence and decision

| Evidence | Status |
| --- | --- |
| Device cold/warm distributions | Pending physical-device exercise |
| Eligible background distributions | Pending physical-device exercise and OS opportunities |
| Actual H3-only versus complete upload counts | Pending paired-device/Signal validation |
| 250 ms versus 500 ms avoided-duplicate comparison | Pending correlated application observations |
| Signal #414 end-to-end reconciliation | Pending; server issue open at implementation |

The owner authorized PR publication on November 10, 2026 with device distributions and Signal #414 validation explicitly pending. This authorization is not measured evidence or release authorization. The external 50-point Python sample is preliminary HTTP latency only and is not substituted for any row above.

Recommendation: retain immediate dispatch until device evidence quantifies the incremental avoided duplicates between 250 ms and 500 ms, processing overhead, and tails/failures. Any future holdback needs an explicit decision on dispatch ownership, completion-triggered release, deadline, cancellation, consent, and bounded H3 fallback, plus verified Signal #414 compatibility. Durable H3 admission must remain immediate regardless of that decision.

## LOC-17 unchanged targeting cadence

This section records the original #880 policy and fixture. [#1055](#capture-age-renewal-and-dispatch-decision--1055) supersedes the 300-second acknowledged delivery threshold, not the separate H3 admission cadence.

Complete targeting means current county, forecast zone, and fire zone are all present. The pusher compares this signature, H3, and current transport/consent identity against its latest complete successful POST acknowledgment. An equivalent newer capture inside 300 seconds is suppressed without advancing the acknowledgment clock. A material geography change remains immediately eligible. Missing or partial codes never establish an unchanged-complete baseline.

A prepared transfer invalidates the previous complete baseline because it may reach Signal even if its acknowledgment is lost. In particular, V4 H3-only delivery can retire previous UGC evidence, so its same-capture completion must remain eligible. Cold process restart treats acknowledgment state as unknown: it recovers the existing durable pending outbox and allows first current delivery rather than persisting a second delivery authority. The existing admission 300-second retention cadence and 30-second failed-admission retry remain unchanged. Signal source freshness thresholds (2 hours When In Use, 6 hours Always, 24-hour hard cutoff) do not require a shorter transmission interval.

For a deterministic stationary scenario, complete captures at 0, 10, 20, and 30 seconds previously prepared four equivalent POSTs; the intended LOC-17 result is one. A current complete capture at 300 seconds becomes eligible again. Boundary changes in any UGC code or H3 remain eligible inside that interval, including return across the same boundary. These are simulated transport assertions, not production traffic or battery measurements.

Device diagnostics use `unchanged_signature_cadence` for suppression and `Presence stage=eligible` reasons `geography_change`, `scheduled_freshness`, and `retry_recovery` at preparation. Existing enrichment trace stages retain their privacy-safe identities. An unknown baseline (including after partial preparation or restart) uses `retry_recovery`; it does not assert that a previous POST failed. Confirm actual `post_started` and `signal_accepted` outcomes on device; tests do not establish APNs receipt or deployment state.

Identical-capture retries retain the existing exact-request dedupe window. The new cadence applies to strictly newer captures. A newest durable intent admitted before an active older transfer acknowledges remains eligible for delivery; the new acknowledgment must not retroactively discard that already-admitted follow-up. Cadence suppression also advances the existing admission revision marker, so a late failed admission cannot recreate equivalent acknowledged work.

## Representative pipeline baseline — #1050

This is a pre-policy-change comparison record. Keep deterministic fixture counts and physical observations separate. A passing fixture establishes behavior for its injected inputs and clocks, not the frequency or duration of that behavior on iOS.

### Physical capture and comparison

Use the quick device recipe above on an unchanged, signed build. Record client build and source revision, device model and OS, network class, authorization and precision, Background App Refresh setting, and verified development Signal deployment/protocol. Record the observation window and all attempted sessions even when there is no accepted fix or wake. Use the same strata and stage definitions for the integrated comparison.

| Stratum | Exercise | Physical evidence |
| --- | --- | --- |
| Cold foreground | Start capture before ordinary process launch. Distinguish restored state from the first newly accepted fix. | Not sampled |
| Warm stationary | Resume the existing process and stay stationary through the cadence window. Count accepted and suppressed work separately. | Not sampled |
| Local movement | Walk normally, tagging same-cell and boundary cases only if independently verified. | Not sampled |
| Travel | Capture normal travel with the device unattended while driving. Keep rapid supersession distinct from transport failure. | Not sampled |
| Significant-change and scheduled execution | Observe eligible Always-authorized significant-change callbacks and scheduled app refresh separately. Record no-grant windows without forcing callbacks. | Not sampled |
| Failure and recovery | Use a controlled offline/reconnect window on the development installation. Record cancellation or expiration only if observed and distinguish retry from a fresh fix. | Not sampled |

For each stratum report attempted windows, observed callbacks/grants, accepted observations, and completed, failed, missing, or censored traces. For a correlated trace, record acceptance-to-codes, acceptance-to-retained intent, acceptance-to-POST, and acceptance-to-accepted ACK, plus codes-to-retention and POST-to-ACK where both endpoints are visible. Keep initial H3 and later enrichment separate. For capture age use callback receipt minus original fix time only when both are available from approved local evidence, retaining only the duration. For wake gaps measure intervals between observed callbacks of the same kind while recording eligibility and observation window. The enrichment trace does not expose capture timestamps or prove that an unobserved wake occurred. Mark any unavailable interval as missing.

Count points response classifications separately (live, local cache, 304 revalidation, fallback). A 304 revalidation contacted the network, a local cache hit did not, and fallback can follow a failed network attempt. Do not derive total network attempts from successful points completions or count a repository invocation as a request. Count actual client POST starts by shape and reason, and report accepted ACKs separately. Report same-capture H3/partial followed by a complete POST as a two-POST sequence, not automatically a duplicate. Count equivalent retransmission and obsolete work separately from intentional enrichment, retry after ambiguous delivery, and material changes. Report the denominator and any unmatched events. A validated ACK proves the client observed acceptance, not independent server readback, reconciliation, targeting, or APNs delivery.

Use the [presence lifecycle validation](location-presence-lifecycle.md#physical-device-matrix) to record reopen/recovery and persistence evidence without exporting outbox contents. Collect resource data only when comparable on the same signed device with a stationary control. Keep raw captures private, and share only stage names, shapes, counts, durations, and redacted environment metadata. Do not export coordinates, cell or zone identifiers, tokens, installation IDs, or a timestamped route.

No physical timing, actual network duplication rate, independent Signal readback, or resource measurements have been obtained for this issue. The physical phase gate remains open pending capture or explicit owner review of the missing evidence. The prior LOC-16 publication deferral above does not apply to #1050. The owner explicitly accepted these gaps for #1051 implementation with the deterministic baseline. That decision does not establish performance or satisfy the integrated comparison in [#1056](https://github.com/justinrooks/project-arcus/issues/1056).

### Deterministic comparison controls

Run the unchanged fixtures on the revision used for the baseline and again on the integrated candidate. The retention callbacks, captured payloads, and simulated acknowledgments below are fixture boundaries, not live HTTP observations.

| Fixture | Comparison control |
| --- | --- |
| `LocationSessionTests/enrichmentStartsAfterAdmissionAndStillRunsForSameCellMovement` | The fixture forces two distinct captures at the same coordinates. It retains the first and offers both observations for enrichment. The second offer is not proof of physical movement or a second GET. |
| `LocationSessionTests/acceptedSameCellCadenceDoesNotBypassThroughEnrichment` | Four forced same-coordinate captures at 0/10/20/30 seconds produce two uploader invocations for the first capture, H3-only then complete, rather than four equivalent complete sends. |
| `LocationSessionTests/completePresenceCadence` | A complete stationary sequence produces one fake upload. Changed geography remains eligible, including the return crossing. The freshness control becomes eligible at fixture time +300 s. Partial or lost-ACK cases still allow completion. Restart does not recover an acknowledged-cadence baseline. |
| `LocationSessionTests/sharedBackgroundCadenceSurvivesCancelledDrainAndReopen` | Cancellation produces no fake delivery before reopen. One eligible pending intent survives and drains afterward, retaining the original capture time for stationary or the latest capture if movement intervenes. |
| `LocationProviderTests/enrichmentAdmissionRecovery` | Injected consent or store failure does not send the failed upgrade. A bounded retry drains eligible work without replaying superseded geography. |
| `LocationProviderTests/scheduledPresenceStopsActiveTransfer` | Injected expiration and task cancellation stop the suspended uploader and preserve the queued intent. Neither fixture exercises a real OS grant. |

Run the six controls using the native unit lane:

```sh
tools/ci/run_test_lane.sh unit -jobs 4 \
    '-only-testing:SkyAwareTests/LocationSessionTests/enrichmentStartsAfterAdmissionAndStillRunsForSameCellMovement()' \
    '-only-testing:SkyAwareTests/LocationSessionTests/acceptedSameCellCadenceDoesNotBypassThroughEnrichment()' \
    '-only-testing:SkyAwareTests/LocationSessionTests/completePresenceCadence(scenario:)' \
    '-only-testing:SkyAwareTests/LocationSessionTests/sharedBackgroundCadenceSurvivesCancelledDrainAndReopen(moveWhileOffline:)' \
    '-only-testing:SkyAwareTests/LocationProviderTests/enrichmentAdmissionRecovery(failure:superseded:)' \
    '-only-testing:SkyAwareTests/LocationProviderTests/scheduledPresenceStopsActiveTransfer(cancel:)'
```

Baseline source revision `107776bff5bf30404596ccc6a6d16251049d88` passed all 6 selected tests (19 parameter-expanded executions, no failures or skips) in Debug, `SkyAware_Tests`, on an iPhone 17 simulator running iOS 26.5 (23F77), Xcode 27.2 (27B52). The finalized native result verified the exact six cases above. An initial selector invocation yielded zero tests and was excluded. Simulator case runtimes are not pipeline latency measurements.

## Capture-age renewal and dispatch decision — #1055

Equivalent newer complete geography becomes eligible for renewal when the last acknowledged capture is at least 60 minutes old, measured at the current offer or dispatch. Once admission reached that age, a later clock rollback does not make the retained renewal redundant. Preparation still checks current consent, applicability and supersession, and the renewal carries its original capture time. A delayed ACK does not buy extra freshness, and a suppressed offer does not become the new baseline. Recovery with no effective acknowledgment, changed geography or identity, and compatible same-capture completion remain independently eligible. The deterministic cadence fixture sends the first capture with a 180-second delay, suppresses equivalent same-cell movement below the 60-minute boundary, and sends a fix captured just before the boundary when offered at 60 minutes. It also verifies both a rollback to just below the threshold and one to before the acknowledged capture.

Keep immediate durable H3 retention and best-effort dispatch. The consumed Signal V4 source and its [same-cell reconciliation regression](https://github.com/justinrooks/arcus-signal/blob/b0cefc5ee6973cd2482f08d00317c70eb636e704/Tests/AppTests/DeviceV3ControllerTests.swift#L363) establish that a newer partial clears omitted UGC and a compatible same-capture completion can restore targeting. [Signal freshness](https://github.com/justinrooks/arcus-signal/blob/b0cefc5ee6973cd2482f08d00317c70eb636e704/docs/device-enrollment.md#location-freshness-and-eligibility) remains capture-based, with 2-hour and 6-hour fresh windows for When In Use and Always respectively. Source compatibility is not a paired deployment check. The #1050 fixture baseline and preliminary HTTP timings do not measure complete readiness, time to accepted ACK, or a reliable enrichment window within real execution grants. No holdback or complete-first fallback is adopted. The outstanding decision needs representative correlated device traces and compatible server acceptance, including slow or failed enrichment and short grants. Immediate H3 can still clear the complete baseline before enrichment, so the renewal change alone does not demonstrate reduced integrated traffic or improved targeting coverage.
