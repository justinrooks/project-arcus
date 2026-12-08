# Ingestion and State

This document describes SkyAware's Home ingestion, acceptance, persistence, freshness, and presentation ownership. Start with the [client architecture overview](README.md) for system composition.

See [Feature Data Contracts](feature-data-contracts.md) for specialized acquisition, validity, domain and derived-consumer requirements. Location lifecycle, notification delivery and installation security remain separate architectural concerns. The linked historical records preserve evidence and earlier decisions; reconcile any remaining contradictions against current source before reuse.

## Ingestion ownership

Home ingestion converges foreground activation, manual refresh, scheduled background refresh, location changes, and supported remote-alert work on common coordination and execution boundaries. This preserves one coherent location-scoped weather truth, avoids competing Home refresh implementations, and makes hot-alert priority and resource ownership explicit.

| Owner | Responsibility |
| --- | --- |
| [HomeIngestionRequest / HomeIngestionPlan](../../Sources/App/HomeRefreshV2/HomeRefreshTrigger.swift) | Express request intent and translate it into executable requirements and compatibility rules. |
| [HomeIngestionCoordinator](../../Sources/App/HomeRefreshV2/HomeIngestionCoordinator.swift) | Own plan admission, joining, serialization, pending work, waiter lifetimes and shared execution. |
| [HomeIngestionExecutor](../../Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift) | Resolve applicable location context, execute provider lanes under the selected policy, orchestrate persistence and staged publication. |
| [HomeRefreshPipeline](../../Sources/App/HomeRefreshPipeline.swift) | Own foreground submissions, lifecycle intent, and visible publication on the main actor. |

The coordinator is an execution authority, not a weather-data authority. Domain repositories and their acceptance boundaries determine which data is canonical; the projection and presentation owners consume that state.

Unified Home ingestion is not a requirement to route every network operation through a full Home plan. Feature-local manual outlook and Storm Setup refreshes, targeted meso notification resolution, independent presence delivery, and WSSI acquisition have distinct scopes. Such paths must respect their own execution, acceptance, and publication boundaries rather than introduce competing domain truth.

## Request coordination

A plan keeps the following requirements distinct:

- **Provenance:** why the request occurred, including lifecycle, manual, movement, and remote-alert intent. It remains useful for diagnostics and trigger-specific behavior but does not alone determine execution class.
- **Execution class:** foreground or background HTTP and latency policy.
- **Lanes and forced lanes:** hot alerts, slow products, and weather. Lane coverage is a requirement for work consideration; forced coverage bypasses ordinary freshness admission, not authorization, validity, cancellation, or resource constraints.
- **Location request:** current prepared context, preparation from the latest accepted observation, preparation with freshness/prompt requirements, or explicit resolved context.
- **Remote-alert context:** targeted alert identity and applicable revision.
- **Fire assessment and acquisition:** an optional exact observation for point-only work, distinct from an independent Fire acquisition offer subject to normal admission.
- **Execution context:** independently scoped background budget/deadline ownership when applicable.

See `HomeIngestionPlan.init(request:)` and `HomeIngestionLocationRequest` in [HomeRefreshTrigger.swift](../../Sources/App/HomeRefreshV2/HomeRefreshTrigger.swift) for the exact trigger matrix and location compatibility rules. Ordinary Home plans include hot-alert consideration; point-only Fire assessment plans have no provider lanes. A plan need not execute every admitted lane on the network.

### Joining and pending work

The coordinator actor runs ordinary Home plans serially, with one merged pending follow-up. Foreground point-only Fire assessment has a separate active slot and one merged pending follow-up. It can use the existing executor's local retained-evidence path while ordinary work is suspended, including during a hot-alert response. Ordinary plans still consider hot alerts first and own all acquisition. Both paths use the same Fire assessment and guarded projection transaction.

An active run may satisfy a new request only when its pending-work class, lane, force, location, exact observation (when requested), Fire acquisition obligation, remote-awareness, and execution-context compatibility checks allow joining. An independent Fire acquisition offer must not be absorbed by a movement-only run that lacks that obligation. Otherwise work is queued or merged within its corresponding pending slot.

Ordinary merging preserves independent Fire acquisition offers, unions lane and force requirements and provenance for ordinary lane-bearing plans, and reconciles location requirements. The newest location-bearing request replaces the pending location requirement. Point observations coalesce to the newest capture timestamp. Superseded, unsatisfiable waiters terminate within their own pending slot rather than remaining suspended. A newer supplied remote context replaces the pending remote context; do not mistake this for independent execution of every targeted request.

Remote-targeted requests cannot join a run lacking remote context or a run that has passed its hot-alert absorption boundary. They may join an eligible remote-aware forced-hot run before that boundary. Receipt-specific acceptance still has its own validation and completion contract.

The coordinator tracks an earliest eligible run number per waiter within its slot. A canceled foreground point assessment drains before the next foreground point assessment starts. Run completion resolves only eligible satisfied waiters in the same slot. Ordinary staged publication carries the executor's run identity. Visible submission identity, location identity, provider source identity, and run identity remain separate. See [coordinator tests](../../Tests/UnitTests/HomeIngestionCoordinatorTests.swift) for serialization, supersession, targeted joining, and publication identity characterization.

### Execution class and deadlines

Foreground participation in compatible ordinary lane-bearing pending work selects foreground execution and clears retained background deadline context. Foreground point-only assessment starts in its own slot with the background budget cleared. Ordinary work retains its execution context. Do not retroactively promote an already active budget-constrained run: incompatible foreground ownership or different submitted deadlines can require a follow-up.

The executor scopes HTTP execution mode across location resolution and provider work. Budget context is task-local and explicitly installed for each coordinator run. Background execution class does not itself imply a scheduled-refresh budget.

| Pending owner combination | Execution-context merge policy |
| --- | --- |
| Compatible ordinary foreground plus background lane-bearing work | Foreground class; no retained background budget. |
| Foreground point-only plus ordinary work | Separate pending slots; retain each slot's execution context. |
| Ordinary bounded background plus unbudgeted background | Retain the bounded context. |
| Two ordinary bounded background contexts | Retain the earlier work deadline. |
| Receipt-involving merge with differing deadlines, one owner unbudgeted | Preserve unbudgeted shared lifetime. |
| Receipt-involving merge with differing deadlines, both owners bounded | Retain the later bounded work deadline; receipt watchdogs remain independent. |

These are the current coordinator merge rules, not a promise that all combinations can join an existing active run. See `submit`, `mergedExecutionContext`, and `startRun` in [HomeIngestionCoordinator.swift](../../Sources/App/HomeRefreshV2/HomeIngestionCoordinator.swift) and [BackgroundRefreshBudget.swift](../../Sources/Features/Background/BackgroundRefreshBudget.swift).

## Cancellation and resource ownership

Caller lifetime, shared execution lifetime, and OS-granted execution lifetime are separate.

- Cancellation removes the actor-owned waiter and resumes its continuation with cancellation exactly once. A removed waiter is no longer eligible for subsequent progress/publication selection; callbacks already in flight cannot be recalled.
- A canceled ordinary waiter does not automatically cancel coordinator-owned work. Fire-and-forget ownership and retained compatible waiters preserve useful shared execution.
- Canceling the final cancelable active owner (point-only, scheduled background or remote receipt) cancels unshared execution. Preserve the work if another active owner remains. Canceled active runs cannot absorb new requests.
- Ordinary queued work can remain after its waiter cancels. Receipt-specific cancellation or cancellation of point-only pending work can retire its own orphaned slot when no pending waiter or fire-and-forget owner remains. Cancellation and supersession in one slot must not retire the other.
- Completion and cancellation are resolved by actor-owned waiter removal. A completion already observed is not undone by later cancellation.

Use structured provider-lane concurrency and explicit task ownership. Do not introduce unowned detached ingestion or enrichment work, unchecked sendability, or cross-actor ModelContext access to work around these boundaries.

### Background and remote execution

[BackgroundRefreshBudget](../../Sources/Features/Background/BackgroundRefreshBudget.swift) uses a monotonic clock for application-owned work and finalization windows, distinct from persisted wall-clock timestamps. Scheduled refresh defaults to 30 seconds total with five seconds reserved for finalization. [BackgroundOrchestrator](../../Sources/Features/Background/BackgroundOrchestrator.swift) includes a quota-one, five-second durable upload pre-drain within cancellation scope and elapsed run time; remaining durable requests survive for later delivery. The cooperative drain deadline does not guarantee termination of a non-cooperative network operation.

[RemoteNotificationReceipt](../../Sources/App/RemoteHotAlertHandler.swift) owns a separate 25-second total application budget with two seconds reserved for completion, its own watchdog, and exactly-once completion. Accepted product evidence can survive subsequent failure or timeout of discretionary work; receiving a payload is not by itself canonical acceptance. See [Notifications](notifications.md) for receipt-specific results and navigation.

These are application policies, not execution guarantees from iOS. Expiration, cancellation, or insufficient remaining budget must stop discretionary background work. Preserve hot-alert priority, foreground-only AQI, and bounded admission of optional Storm Setup enrichment; their detailed acquisition and acceptance rules are in [Feature Data Contracts](feature-data-contracts.md). WSSI background assessment reads accepted local data rather than starting background acquisition.

The scheduling fallback, cadence, authorization, durable presence delivery, and notification policies will be covered with lifecycle and notification ownership. Do not conflate them with coordinator plan priority.

## Foreground orchestration

[HomeRefreshPipeline](../../Sources/App/HomeRefreshPipeline.swift) retains a hot-alert-first prime followed by a non-blocking full follow-up for scene activation and context-change flows. Prime resolves or receives the applicable context and requests forced hot alerts; the follow-up uses the context returned by prime when available. This avoids repeating GPS/NWS preparation unnecessarily. Manual and timer refreshes do not use this two-stage path.

The pipeline retains deferred context-change intent while foreground work is in flight and re-evaluates it against the active scene and current context before submitting the deferred refresh. Preserve movement correctness when reducing latency; the original two-stage design should not be removed merely because it appears complex. Evaluate changes against concrete runtime evidence.

### Location reuse is scope-specific

Only the dedicated scheduled-refresh intent can admit the scheduled durable-context reuse path; explicit contexts and incompatible merged work must not inherit it merely because background provenance is present.

[BackgroundLocationContextReusePolicy](../../Sources/Infrastructure/Location/BackgroundLocationContextReusePolicy.swift) allows complete, valid, accurate, movement-free context within a 90-minute product privacy tolerance under eligible authorization. When-In-Use authorization permits eligible reuse but not a fresh background fix; Always authorization may attempt fresh resolution when reuse is ineligible. The tolerance is not a guarantee of scheduler timing.

[ForegroundDurableContextReusePolicy](../../Sources/Infrastructure/Location/ForegroundDurableContextReusePolicy.swift) is a characterized future fast-path policy, not an established runtime integration. Existing durable v1 records cannot establish capture authorization or trusted current grid identity. The policy requires a complete context at most 15 seconds old, matching authorization, trusted matching H3 and NWS grid cell, and no movement/invalidation evidence. Eligible reuse has no upload side effect and requires independent refresh-behind. Fresh observations retain their original capture time. Do not treat this policy's existence or its tests as proof that foreground durable reuse is active.

See [Location and Lifecycle](location-and-lifecycle.md) and [installation security](../security/installation-enrollment.md) for context validation, privacy, storage and NWS enrichment.

## Canonical acceptance

Acquisition attempts, transport responses, domain acceptance, projection commits, and consumer publication are different events. A successful HTTP response does not establish domain truth; a successful domain transaction does not prove a location projection has been committed. Presentation must respect the authority of the data it consumes.

Distinguish authoritative empty from unavailable, invalid, skipped, expired, cancelled and failed. An eligible accepted empty result can remove a previous threat; missing or unaccepted evidence must not manufacture a quiet assessment. Retain eligible accepted data across failed attempts without extending its validity or promising indefinite display as current. Use explicit domain outcomes when absence has different behavioral meanings; do not introduce a generic provider result framework merely for uniformity.

Transport fallback does not establish a new accepted projection or freshness by itself. Individual repositories may have bounded merge/reconciliation behavior for cached inputs; do not infer identical mutation semantics across every provider. Source provenance and admission timing are separate from domain validity.

### Forecast assessment ownership

The [point-assessment contract](location-and-lifecycle.md#point-assessment-contract) governs location applicability. Shared ingestion coordinates admission, coalescing and execution budgets. Each forecast domain owns its accepted revision. [WSSI](feature-data-contracts.md#wssi-and-winter-impacts) accepts each product/day slot independently. [SPC Day 1](#accepted-day-1-revision-and-local-assessment) accepts categorical, hail, wind and tornado geometry as one revision and produces two local outputs, Storm Risk and Severe Risk. Fire accepts independently of the convective batch.

| Event | Authority |
| --- | --- |
| Location capture | The accepted observation carries the coordinates and capture time used to identify and order location evidence. |
| Source validity | The product's source window determines when the forecast applies. Issuance identifies the forecast cycle. |
| Source acceptance | The domain store validates and commits source evidence. Its acceptance time records when the app accepted the revision and stays fixed when retained data is evaluated again. |
| Local evaluation | The domain evaluator applies eligible accepted evidence to the observation's coordinates and the evaluation time. |
| Projection commit | For Home-backed outputs, the projection store owns the durable location projection. An acknowledgement identifies the committed state available to downstream consumers. WSSI reads accepted slot snapshots and evaluates them directly. |
| Local publication | The ingestion and presentation paths expose applicable results to their consumers. The time a result becomes visible or a derived snapshot is written is distinct from location capture, the source window and source acceptance. See [Widgets](feature-data-contracts.md#widgets) and [accepted awareness](feature-data-contracts.md#app-intents-and-accepted-awareness). |

### Fire point-assessment pilot

Fire is a worked example alongside [WSSI](feature-data-contracts.md#wssi-and-winter-impacts) in which accepted forecast geometry is reassessed on movement, forecast changes and relaunch. Its independent acceptance lets Fire update while Day 1 convective risk retains its own revision. This preserves usable data when one domain fails and requires each domain to carry its own applicability proof through local evaluation, commit and publication. Existing ingestion continues to coordinate acquisition.

The existing Home coordinator schedules both forecast acquisition and local Fire assessment. Foreground activation, manual refresh, and scheduled background refresh retain their established acquisition admission. A foreground observation change can offer local assessment directly from accepted coordinates, including after cold hydration, before NWS context or a Home refresh key changes. Foreground and background movement runs use retained Fire when applicable and can still acquire due convective products. A standalone background location callback runs through its existing handler and budget. If another accepted callback arrives while it is active, it can queue the newest point for local assessment through the same coordinator.

Delivery uses the exact accepted observation and the [retained Fire revision](feature-data-contracts.md#fire-point-assessment). Hot alerts run first in ordinary ingestion. Fire reaches the projection commit boundary before unrelated Home snapshot reads. A separate foreground observation offer can also commit retained evidence during either wait. Accepted alerts retain presentation precedence. The accepting run alone can carry the UUID from a qualified undated empty transaction. A later opportunity uses independently effective retained evidence. Automatic foreground activation tries retained Fire before requesting recovery. If an eligible point has neither an applicable retained forecast nor a current committed assessment, the network-backed fallback from [#972](https://github.com/justinrooks/project-arcus/pull/972) can still recover missing proof. Ordinary acquisition keeps its independent admission.

The projection store commits Fire independently of the regional Home projection so it can accept a point while NWS context is still resolving. The transaction serializes the save with accepted Fire revision replacement and provider observation acceptance. It checks capture identity, including the timestamp on a return to the same coordinates, then checks source applicability, observation age, execution budget and cancellation at save. The acknowledgement carries the exact committed record. A rejected candidate or failed save leaves prior durable data intact.

Today reads the committed Fire record alongside the accepted source. The latest usable accepted location selects the displayed observation and filters the eligible regional cache while context resolves. That selection persists when a forecast or point-assessment window expires. Fire promotes independently of weather, alerts and Day 1, including when the same risk applies at a new accepted point. The visible reducer verifies the selected observation and source revision and reevaluates applicability at expiry. While a new stationary capture is being assessed, Today can present prior dated Fire proof from the same exact coordinates if the location authority has observed uninterrupted continuity, both captures are eligible, and the source revision is still effective. The original capture's deadline still applies. Movement, including a return to the same coordinates, and location evidence cutoffs break this handoff. The replacement commits against its own exact observation. Dated evidence can hydrate from disk for the same accepted point. An undated empty can enter the projection only with the accepting run's revision UUID and is visible for that observation in that process. A later process needs a new accepting opportunity. Widgets and accepted awareness publish the [committed Fire point and dated source evidence](feature-data-contracts.md#widgets). Regional compatibility values and notification comparison are updated from committed point evidence. The [notification contract](notifications.md#accepted-risk-transitions) defines when a comparison can advance. [Home refresh pipeline tests](../../Tests/UnitTests/HomeRefreshPipelineTests.swift) exercise movement, restart, foreground recovery, publication, comparison and Map reload. The [provider tests](../../Tests/UnitTests/SpcProviderSyncMapProductsTests.swift) exercise source validity boundaries and transaction rollback.

During same-cell point reassessment, Today can show the prior dated Fire result as history under the [display-history bounds](location-and-lifecycle.md#point-assessment-contract). The foreground offer tracks completion for its exact observation. While an eligible point has an outstanding foreground offer and no applicable Fire result, Today can present local Fire as resolving, including when offline. Completion for that observation, loss of point eligibility, or leaving the foreground clears that local resolving state. A terminal Fire outcome is unavailable even while unrelated Today startup or location preparation continues. Active product work can still resolve Fire. If its replacement is already durable, Today can read it before the query observes the new row. Unavailable or retired evidence cannot supply the previous-location row. This path feeds supporting presentation only. Current Fire classification, quiet, widgets and notifications continue to consume applicable assessment evidence.

## Domain persistence

### SPC map products

[SPC map ingestion](../../Sources/Providers/SPC/SpcProvider+Syncing.swift) stages candidate products and validates geometry and source metadata before accepted replacement. Never invent issuance, validity or expiry timestamps from the acquisition time when source metadata is malformed.

Convective and fire are independent acceptance domains. Categorical geometry anchors the coherent Day 1 convective batch (categorical, hail, wind, tornado); fire RH has its own source window and transaction. One domain may accept while the other retains eligible prior rows.

- Missing, malformed, inconsistent, expired or otherwise invalid candidate data rejects the affected domain. Transport fallback cannot authorize map replacement.
- Valid empty severe layers and recognized no-area geometry are legitimate when supported by coherent accepted evidence. Empty categorical with material non-categorical geometry is not a coherent all-clear. A coherent all-empty batch can clear active risk; do not store synthetic all-clear polygons.
- Verified future-valid Day 1 and Fire products are deferred until applicable. Future issuance and expired windows reject current acceptance. Deferral records the next validity boundary in the existing feed sidecar.
- Stage before mutation; replace accepted windows without deleting unrelated future windows. Clear only the affected scope when a coherent batch proves absence.
- Commit accepted geometry through [SpcMapBatchPersistenceRepo](../../Sources/Repos/SpcMapBatchPersistenceRepo.swift). Day 1 and Fire each save their evidence and geometry in a separate transaction with rollback on failure or cancellation before commit.

The original [SPC stability playbook](../plans/spc-map-ingestion-stability-playbook.md) documents why transient ingestion must not clear real threats. Its broad rejection of empty/future-only categorical candidates predates the current no-area, accepted-all-clear and deferred-validity rules.

### Accepted Day 1 revision and local assessment

`SPCAcceptedDay1Convective` records the accepted revision identity, source window when available, acceptance time and expected geometry-row counts. Geometry and the revision are committed together. A forecast with an older issued or valid date than the accepted dated revision cannot replace it; a future issuance cannot establish acceptance.

A local Day 1 assessment requires a unique effective accepted revision, a valid point and, for material forecasts, matching source-window rows, expected counts and nonempty polygon geometry. Missing, inconsistent or ineffective evidence is unavailable, not a new all-clear. A coherent undated empty batch may authorize an immediate all-clear only for its newly accepted source; it does not create a reusable validity window.

`HomeProjectionStore.commitCore` revalidates the assessed revision, effective window, point and applicable active projection boundary before committing Day 1 risk. The repository and projection store coordinate revision validation and save with a shared synchronous lock. They remain separate transactions; this is not a cross-ModelContext transaction or a general instruction to add locks.

An effective retained revision may support a new local assessment when acquisition fails or is skipped. Reprojection retains the original source acceptance time and does not imply a new forecast acceptance or notification transition. If revision proof becomes unavailable, preserve eligible prior projection state rather than replacing it with a fabricated quiet value.

See [Day 1 acceptance implementation](../../Sources/Repos/SpcMapBatchPersistenceRepo.swift) and [projection revalidation](../../Sources/Repos/HomeProjectionStore.swift). Future-day categorical and hazard forecast contracts have separate source and acceptance rules.

### Accepted Fire revision

`SPCAcceptedFire` records the revision UUID, source issuance and validity when present, acceptance time, transport provenance, payload digest and exact geometry-row IDs. Fire checks the entire candidate and evaluates the source window after fetch and again before save. A dated candidate is effective from VALID inclusive to EXPIRE exclusive, with issuance at or before evaluation. The revision and its matching Map rows replace prior state in one SwiftData save.

Fire rejects an issuance or validity start that precedes the last accepted dated revision. A live or network-revalidated response can correct the same window. An identical dated response can reuse an effective revision when its rows still match. A local HTTP cache hit can only reuse that dated revision. Error fallback provides no acceptance authority. The feed sidecar records scheduling and network-backed acceptance outcomes independently of the SwiftData transaction.

A single dated No Areas sentinel establishes qualified emptiness for its source window. A network-backed empty feature collection has no source dates and is effective only when the caller supplies its accepting revision UUID. An undated empty retains the last dated ordering floor. Neither form writes synthetic polygons. Missing or malformed evidence provides no new coverage.

The additive V9 migration preserves legacy Fire rows and last-assessed Home projections from V7 and V8. It creates no revision from those rows. The additive V10 migration preserves V9 state and starts with an empty Fire point projection. Today uses the [retained point assessment](feature-data-contracts.md#fire-point-assessment) after the projection store acknowledges its save.

The [frozen migration fixtures](../../Tests/UnitTests/Fixtures/FirePreviousSchema/) contain synthetic legacy Fire geometry and a matching last-assessed Home projection. V7 uses the schema from SkyAware v1.5.1 at `c151345a6fe82c80c5f28cf408125dab87be0729`. V8 uses the pre-change schema at `7fc879527e687c74de41840d1af7580c9d7f5038`. Both stores were seeded on an iPhone 17 simulator running iOS 26.5 with Xcode 27.2 and copied as single SQLite databases with their WAL contents included.

### Coherent hot collection

[ArcusAlertProvider](../../Sources/Providers/ArcusAlertProvider.swift) distinguishes location-scoped and targeted sync outcomes. [AlertRepo](../../Sources/Repos/AlertRepo.swift) reconciles alert lifecycle and revision identity; a successful empty upstream response is not a blanket instruction to delete all persisted alerts.

[HomeSnapshotStore](../../Sources/App/HomeRefreshV2/HomeSnapshotStore.swift) assembles applicable canonical alerts and the H3-scoped Arcus meso collection through [ArcusMesoProvider](../../Sources/Providers/ArcusMesoProvider.swift). The complete hot projection is eligible to advance only when location-scoped alert acceptance and meso collection acceptance both hold. The meso collection accepts live or revalidated responses; local-cache, fallback and failed reads do not establish a new accepted collection. A targeted alert/meso can be accepted independently without proving coherent location-scoped refresh.

The projection represents the accepted assembled collection, including legitimate empty collections, not simply the count returned by the last endpoint. Failed or incomplete coherent acceptance preserves the prior hot slice. This supersedes the historical description of Home hot acceptance as a pair of Arcus alert and direct SPC meso sync operations. Alert revision, lifecycle and notification-specific acceptance are governed by their own contracts.

### Outlook discussions

[ConvectiveOutlookRepo](../../Sources/Repos/ConvectiveOutlookRepo.swift) treats SPC RSS as a publication feed, not a complete Day 1–3 collection. Current discussion pages bootstrap omitted days; eligible incoming issuances are combined with previously accepted content. Malformed recognized RSS products or missing channels reject that candidate input, not necessarily a separate valid current-page acquisition.

Validate source issuance and validity without manufacturing current timestamps. Forecast day is a source role, not a local calendar date. Retain the latest eligible validity period for each role, deduplicate issuances and titles, and bound history using the source policy. Re-read accepted state after suspension and evaluate eligibility at commit time to prevent an older request from removing a newer period. Replace the accepted collection and its acceptance marker in one save; roll back failed saves. Local-cache and fallback responses do not establish a new accepted collection. Manual refresh must honor the provider's typed outcome.

## Projection transactions

[HomeProjectionPersisting](../../Sources/Repos/HomeProjectionStore.swift) requires explicit `commitCore` semantics. Do not provide a decomposed default implementation that lets a conformer claim atomicity while performing independent saves. Production stages authorized weather, slow-product and hot-alert updates and applicable comparison state in one actor-owned core save; test conformers must preserve the same transaction contract.

Skipped slices retain accepted state; explicitly authorized empty slices can clear it. The weather double optional distinguishes no update from an explicit empty update. Convective and fire update authority remains separate. Persistence acknowledgement returns the exact committed record, derived risk change, widget publication input and applicable accepted Day 1 assessment. The store rolls back failed saves.

A newly accepted Day 1 assessment advances the convective visibility marker independently of Fire and weather. Reprojecting retained Day 1 evidence carries its original source acceptance time.

[HomeIngestionExecutor](../../Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift) uses that acknowledgement for projection-backed publication. A failed projection save does not invalidate independently accepted canonical domain data: retain a prior durable projection when available, otherwise suppress core replacement. Canonical data remains available for applicable independent evaluation and a later successful run can repair publication. Do not manufacture committed risk changes or publish an uncommitted candidate as accepted widget state. A skipped/no-update attempt may still consume an eligible retained projection; a missing projection-store seam does not establish accepted core status.

Optional enrichment has its own persistence boundary. AQI preserves eligible same-location state on skip, failure or unavailable persistence, and publishes replacement only from the accepted returned record. Older AQI observations cannot replace newer persisted observations. Do not introduce a live-only AQI fallback after a failed save. See [Feature Data Contracts](feature-data-contracts.md) for Storm Setup, WSSI and derived consumer acceptance.

Risk comparison state is persisted with the applicable risk commit; foreground observation and background comparison are distinct modes. Rejected domains or failed projection saves must not manufacture a forecast-transition baseline. Detailed comparison identity, eligibility and delivery belong with the notification contract.

## Projection identity, readiness and retention

[HomeProjection](../../Sources/Models/Home/HomeProjection.swift) partitions durable state by H3 and normalized county, forecast and fire-zone identifiers. The refresh key, projection key, risk comparison key (resolution-8 H3), source identity and consumer presentation identity serve different purposes; do not collapse them simply because they share geographic inputs.

Display readiness requires useful core content: weather, risk values or accepted hot-alert load evidence. Legitimately empty hot collections can establish readiness. A location-only row or optional enrichment alone is not a display-ready core; not every core slice must be present.

[Projection retention](../../Sources/Repos/HomeProjectionStore.swift) preserves the active row, newest display-ready startup fallback and a bounded set of recent useful projections, ranked by update/view recency. The current recent-useful policy is 10 rows within 30 days; that is not a strict total-store cap. Other candidates are staged across sweeps before deletion. The active projection is rechecked and protected through the final save using [HomeProjectionRetentionCoordinator](../../Sources/Repos/HomeProjectionRetentionCoordinator.swift); a context change during cleanup must not delete the newly active row. A staged candidate is not a deletion entitlement.

## Persistent-store lifecycle

[SkyAwarePersistentStoreBootstrap](../../Sources/App/SkyAwarePersistentStoreBootstrap.swift) owns the versioned schema, explicit migration plan and evidence-based recovery. Consult those definitions for exact schema versions and stages; their existence does not prove that each version shipped independently.

- Try opening the existing persistent store. A locked device does not necessarily make an already accessible store unavailable.
- Distinguish protection/access, ambiguous opening errors and positive incompatibility/corruption evidence. An opaque SwiftData error is not sufficient reason to erase or quarantine a healthy store.
- Only attempt quarantine recovery with actual store files, protected data available and appropriate recovery evidence. Preserve store components and recoverable partial quarantine/rollback state if recovery fails.
- Bound quarantine retention and exclude diagnostic stores from backup. Do not turn recovery into routine cache deletion.
- Defer unavailable production startup for retry rather than silently substituting a transient store. Deterministic in-memory UI-test composition is explicit and not production persistence evidence.

Follow the local [SwiftData guardrails](../../Sources/AGENTS.md#swiftdata-persistence-guardrails) and their shared engineering reference for disk-backed save/fetch/reopen, shipped-schema compatibility, migration, repeated focused verification and full unit-lane requirements. JSON coding tests and in-memory-only SwiftData tests do not establish on-disk compatibility.

## Durable feed state

[FeedStateStore](../../Sources/Infrastructure/Ingestion/FeedStateStore.swift) owns a versioned, actor-isolated JSON metadata sidecar, separate from SwiftData. It contains no weather payloads. Canonical repositories own accepted data; projection storage owns durable location-scoped representations. The sidecar records feed-specific evidence for admission and consumer invalidation, not an alternative source of domain truth.

Keep the clocks distinct:

| Evidence | Meaning |
| --- | --- |
| Last attempt | Work was attempted, not necessarily completed successfully. |
| Last network success | A live or revalidated response was obtained. |
| Last canonical acceptance | The feed's applicable acceptance boundary acknowledged data. |
| Last validity observation | Feed-owned recorded validity evidence, not necessarily source expiration. |
| Source issuance and validity window | Domain-owned applicability of the accepted weather product. |
| Projection load time | When a particular location-scoped slice was committed. |
| Monotonic work deadline | Remaining execution budget, not a wall-clock weather timestamp. |

Sidecar updates merge network-success, acceptance and validity timestamps monotonically; latest-attempt provenance, failure and deferral follow attempt ordering. A completion at the same attempt time takes precedence over a provisional cancellation marker; deterministic tie-breaking handles other equal-time updates. Accepted generation advances on an owner-reported acceptance; generation notifications are emitted after successful sidecar persistence. These are invalidation hints, not domain values or universally network-verified revisions.

The store atomically replaces the sidecar and bounds records by most recent attempt (default 32). Missing metadata is not accepted evidence. Corrupt metadata reads fail; a subsequent update can reconstruct the sidecar. Unsupported versions fail rather than being silently overwritten. Non-finite or future-dated attempt, success, acceptance and validity evidence is invalid; the separate deferred-until field deliberately describes a future applicability boundary. Missing or unusable metadata makes the applicable refresh eligible, subject to normal authorization, force, cancellation and resource policy. Do not destroy canonical data to repair admission metadata.

### Acceptance is feed-specific

| Feed identity | Acceptance boundary |
| --- | --- |
| `arcus.alerts` | Repository acknowledgement, including permitted cached merges; error fallback records transport failure and does not establish network success. |
| `home.hot.<projectionKey>` | Complete coherent location-scoped collection and acknowledged projection commit. |
| `home.weather.<projectionKey>` | Successful WeatherKit result and acknowledged projection commit. |
| `spc.map.convective`, `spc.map.fire` | Independent network-backed accepted domain saves. |
| `spc.outlook` | Network-backed accepted discussion collection save. |
| Future-day SPC feeds | Independent accepted forecast persistence and network-backed metadata acceptance. |

[ArcusAlertProvider](../../Sources/Providers/ArcusAlertProvider.swift) records repository-level acceptance independently from coherent Home hot freshness. Its generation may advance after a cached merge without new network success. Targeted remote work does not advance coherent Home freshness. Do not use one feed's generation as evidence of another feed's freshness.

## Refresh admission

[HomeIngestionExecutor](../../Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift) hydrates applicable [HomeFreshnessState](../../Sources/App/HomeRefreshV2/HomeFreshnessState.swift) from durable feed evidence when the production sidecar is available. The in-memory value is an execution/read-model input, not the primary durable scheduling authority.

- Hot and WeatherKit admission are scoped by projection identity. Missing location context cannot establish a location-scoped acceptance.
- Current map admission requires usable records for both convective and fire domains, using the older accepted timestamp. Outlook admission is independent; successful map work cannot hide a failed outlook and vice versa.
- Automatic foreground work bypasses the map cooldown for Fire recovery only when an eligible point lacks applicable retained or committed evidence. A missing regional Fire value alone does not trigger acquisition.
- Slow products and weather use an accepted-date predicate requiring positive generation, no latest failure or deferral, live/revalidated provenance and coherent acceptance time. Coherent hot admission uses its own positive-generation/no-failure predicate because it has a different acceptance boundary.
- Forced lanes bypass the corresponding executor freshness interval, not all provider cooldowns, authorization, validity, cancellation or resource checks. Follow the individual policy and provider definitions for exact admission behavior.

### Interruption and restart

Applicable hot, map, outlook and WeatherKit attempts try to record provisional cancellation/failure metadata before acquisition. This marker means successful acceptance has not yet been established, not that cancellation has already occurred. Only the appropriate acknowledgement finalizes accepted freshness. WeatherKit can successfully return authoritative nil; it still requires an acknowledged projection save. When the provisional or final failure metadata is successfully persisted, failed, rejected, interrupted or fallback-only attempts remain eligible for retry under their applicable admission policies, including after restart. If the provisional write fails, an older fresh record may survive; an interrupted attempt is not guaranteed to make the feed eligible after restart.

Sidecar and canonical repository saves are separate transactions. A canonical save may succeed while its metadata write fails; do not claim a distributed transaction. The conservative policy is to prefer redundant acquisition over unsupported freshness. Sidecar failure must not erase accepted weather data.

## Temporal validity and cooldowns

Network-verified future-valid convective candidates can be deferred rather than rejected as malformed or accepted as current risk. The SPC sidecar records `lastDeferredUntil` without advancing canonical acceptance. The executor's accepted-date predicate treats a deferred record as not fresh; this is not a dedicated wake-up timer at the validity boundary. Canonical source-window checks continue to govern usable retained assessments.

[SpcProvider](../../Sources/Providers/SPC/SpcProvider.swift) and [its sync implementation](../../Sources/Providers/SPC/SpcProvider+Syncing.swift) retain a short process-local current-map cooldown after fully accepted work. Partial acceptance does not establish that cooldown. Future-day categorical and hazard acquisition have their own accepted identities and process-local cooldowns; failed future-day acquisition can retry on subsequent provider invocations independently of the current-map cooldown. These are not independent OS jobs.

Keep OS background scheduling, durable feed admission and provider-local cooldowns separate. The scheduler controls opportunities to execute; admission determines which requested work is due; provider policy suppresses redundant acquisition or admits specific retries. Exact cadence, jitter and OS lifecycle behavior belong to [Location and Lifecycle](location-and-lifecycle.md).

## Transport provenance and fallback

[HTTPDataDownloader](../../Sources/Infrastructure/Networking/HTTPDataDownloader.swift) distinguishes live acquisition, network-revalidated cached representation (304), local HTTP cache and error fallback. These describe how bytes were obtained, not domain acceptance. A 304 can support acceptance if the applicable representation and domain requirements are satisfied. Local cache and error fallback do not themselves prove new network success or authoritative absence.

HTTP response cache, canonical application cache and Home projection are separate. Rejecting transport fallback must not erase eligible accepted application data. Accepting transport fallback does not necessarily authorize replacing it; preserve each domain's acceptance and lifecycle rules.

### Feed-specific error-fallback policy

Maximum-age fallback requires a parseable origin HTTP `Date` header, nonnegative age and age within the configured limit. Missing, malformed, future-dated or excessively old dates reject fallback. This is transport-representation age, not product validity or application retention duration.

| Client | Error-fallback tolerance |
| --- | --- |
| [Arcus alerts](../../Sources/Clients/ArcusClient.swift) and [mesos](../../Sources/Clients/ArcusMesoClient.swift) | 2 minutes |
| [NWS](../../Sources/Clients/NwsClient.swift) | 2 minutes |
| [SPC](../../Sources/Clients/SpcClient.swift) | 10 minutes |
| [Storm Setup](../../Sources/Clients/StormSetupClient.swift) | 5 minutes |
| [AQI](../../Sources/Clients/AirQualityClient.swift) | 60 minutes |
| [Forge WSSI](../../Sources/Clients/ForgeWSSIClient.swift) | Explicit revalidation; no error fallback |

These are intentional per-client policies, not a universal safety-critical age. The generic HTTP layer retains an unrestricted legacy option; callers must choose appropriate policy. Do not infer all HTTP requests have the same fallback protections.

### Execution and specialized transport

The shared transport applies task-local foreground/background policy. Budgeted background requests cap timeout by remaining work, admit retry delay only if it fits, enforce an in-flight deadline, and propagate cancellation. Retry-After is bounded and jittered according to the applicable policy. Deadline fallback is available only while work remains and the GET fallback policy permits it; otherwise cancel. Failed writes do not become successful cached reads. Refer to the transport implementation for exact retry and timeout defaults.

Storm Setup specializes foreground HTTP with a 30-second timeout and no retry delays; it does not use the generic foreground policy unchanged. Forge WSSI uses explicit conditional revalidation: exact requested URL, network-backed response, and matching validator evidence for cached-body recovery after 304. It preserves legitimate bodyless 304s, rejects ordinary error fallback and requires a complete body for a missing immutable geometry revision. Manifest and geometry acceptance remain with WSSI's domain owners.

## Accepted visible revisions

[HomeVisibleRevision](../../Sources/App/HomeVisibleRevision.swift) derives a location-scoped accepted presentation from persisted records. Regional core acceptance still controls weather and the persisted regional risk projection. The independent [Fire point projection](#fire-point-assessment-pilot) supplies current Fire. Independently accepted alerts/mesos, optional enrichment and location display metadata may advance without replacing the regional core. A new core requires accepted weather or applicable slow-product evidence; older same-key observations cannot replace it merely because another slice was updated.

Today displays Storm Risk and Severe Risk from one [Day 1 assessment](#accepted-day-1-revision-and-local-assessment) keyed to the exact accepted observation and forecast revision. The projection store can evaluate effective retained geometry before NWS context or ordinary ingestion completes, including offline. Only an applicable result supplies classification. A dated result may carry across a stationary recapture with uninterrupted location evidence while its original deadlines hold. An undated empty is visible only for the observation in the accepting core acknowledgement and cannot seed a reusable lookup. The hero and both rows use the same readiness while urgent results retain precedence. This display path does not write projections, acquire forecasts, or change notification or widget acceptance.

A Fire-only commit can fill previously missing Fire Risk while the visible regional core continues to use the same Day 1 and weather acceptance markers.

A hot-alert-only prime can update applicable alerts but cannot certify the weather/risk core. Preserve the historical hail-to-wind regression: a prime must not insert a false intermediate quiet assessment before the accepted replacement forecast. A complete slow-product certification normally requires both domain acceptance controls; current Day 1 revision revalidation and retained-assessment paths have their own explicit evidence rules. Refer to the executor and projection commit rather than inferring certification from a completed lane.

Before a core exists, a resolved projection scope can present an alert-only revision with accepted hot-load evidence and nonempty active alerts. If supplied, the accepted current-point H3 must match. Expired alerts are filtered using the earlier of their end and expiry; alert-only presentation cannot establish weather/risk acceptance and explicitly masks unaccepted core values. Unresolved startup fallback does not use this alert-only exception. Optional enrichment, empty alert-only results and location metadata cannot manufacture a core. Authoritative-empty visible core requires the weather, slow-product and hot acceptance markers as well as empty applicable core and alert values.

Location display metadata can advance independently for an applicable newer observation; late enrichment may supply a place name for the same capture without promoting a new assessment. Do not revive an older capture's name as though it belongs to a newer unnamed observation. See [HomePresentationSnapshot](../../Sources/App/HomeView+PresentationState.swift) for capture and key checks.

## Presentation selection and ownership

Production [HomeProjectionObservation](../../Sources/App/HomeView.swift) derives the visible revision from the current keyed projection, or the newest display-ready startup candidate before location resolution. Retain accepted same-key content across observation gaps; a changed key invalidates the prior visible revision. Do not fill missing weather for a resolved location with a different location's cached risk. Startup fallback is last-known context, not proof of a currently resolved location.

[HomePresentationSnapshot](../../Sources/App/HomeView+PresentationState.swift) composes the accepted revision and applicable readiness/display metadata. Production weather/risk and enrichment are persistence-derived; transient pipeline payloads are available only for explicit static UI-test composition. The pipeline still contributes resolved-location and committed-alert keys and refresh activity. The pure `HomeVisiblePresentation` transition contract in HomeVisibleRevision.swift characterizes accepted promotion, context and refresh outcomes in tests/previews; do not assume it is the sole production runtime state machine.

### Staged publication

[HomeIngestionExecutor](../../Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift) publishes core before optional enrichment. Persisted acknowledgement, retained-state publication and suppressed core are distinct. A successful provider or progress event alone cannot promote the visible core.

[HomeRefreshPipeline](../../Sources/App/HomeRefreshPipeline.swift) associates a visible submission UUID with the accepted executor run and refresh key. Only the latest visible submission applies staged results. Enrichment must belong to the applicable accepted core; Storm Setup activity has additional run/context and manual-attempt guards. A later compatible waiter can adopt an already applied core for Storm Setup when run identity and current context match, without publishing a redundant core. Final snapshot handling must not reapply an already-published core or resurrect a suppressed one. Equivalent committed alert snapshots are not republished. Execution identity, submission identity, projection identity, refresh identity and accepted source revision are not interchangeable.

### Activity is not content

[TodayContentState](../../Sources/Features/Summary/TodayContentState.swift), [LocalAlertsDisplayState](../../Sources/Features/Summary/LocalAlertsDisplayState.swift) and the feature presentation models derive readiness and activity separately from accepted payloads. Preserve useful applicable cache during refresh or failure. Distinguish no-cache resolution, accepted empty, unavailable, offline/degraded, failed refresh with cache, location unavailable and persistence unavailable. Initial core resolution is scoped to the applicable attempt; optional work does not extend it into a new full-screen loading cycle. The coordinator sends revisioned snapshots of active progress scopes, including the current snapshot for a compatible late join. The pipeline retains a run while it has a live observer, rejects older snapshots, and retires that run independently of other submissions. Only admitted provider scopes for the current refresh key contribute a local activity indicator. Location preparation and outlook-only acquisition can affect resolution without producing a Today dot. Storm Setup uses its own run- and context-scoped start and finish events. Activity can settle before accepted content changes.

Automatic refresh is normally quiet with cache; manual refresh owns explicit feedback and accessibility events. Cancellation is not automatically a failed refresh. Manual completion and failure effects must respect attempt and location ownership. Same-location weather retention and the accepted visible weather decision must remain coherent across Today sections. Alert-specific failure is distinct from an unrelated refresh failure; Outlook retains eligible cached rows or accepted-empty evidence rather than treating a failed empty result as quiet.

[North Star](../product/north-star.md) owns product meaning; [States and Accessibility](../design/states-accessibility.md), [Today design](../design/today.md) and [Map design](../design/map.md) own visual state, restrained motion, copy and accessibility treatment. Do not duplicate these requirements or use UI transitions to repair acceptance defects.

## Reactive consumers

Accepted feed generations are invalidation hints. Reread the relevant provider/repository; the event is not domain data, a new network success, or proof that a consumer replacement is already ready.

### Map

[MapScreenView](../../Sources/Features/Map/MapScreenView.swift) subscribes while visible and scene-active, schedules an initial reload, and cancels observation/reload work on exit. [MapAcceptedUpdateScope](../../Sources/Features/Map/MapAcceptedUpdateScope.swift) maps accepted feed identities to affected render inputs:

- Current convective and fire feeds affect their respective thematic plans.
- Future-day categorical and hazard feeds affect only their supported forecast selections.
- Arcus alert acceptance affects warning overlays; coherent Home hot acceptance affects meso and warning inputs.
- Unrelated feeds do not invalidate Map.

[MapFeatureModel](../../Sources/Features/Map/MapFeatureModel.swift) rejects duplicate/older observed generations, unions pending scopes and fences staged replacement by input revision, cancellation and pending reload. Read only affected inputs for scoped invalidation; full reloads remain explicit. Publish affected plans together, preserving unaffected materialized scenes and the current accepted scene during resolution. Failed/cancelled reads preserve applicable prior content; accepted empty may clear it. Equivalent plan content need not rematerialize unchanged scenes. Preserve selection and camera independently of acquisition/replacement.

SPC geometry and warning reads use canonical local queries. The current Arcus meso query is an exception to a universally cache-only Map path: it can acquire over HTTP and requires live/revalidated collection evidence for replacement. Visible foreground refresh generation may also trigger a dedicated meso reload. Do not claim all Map reloads or entry navigation are network-free. Exact forecast support, meso lifecycle and scene materialization rules are feature-owned.

### Cached detail

[ReconciledAlertDetailView](../../Sources/Features/Alert/ReconciledAlertDetailView.swift) seeds from the selected cached alert DTO, subscribes to relevant acceptance events and immediately reconciles against the canonical local repository to cover changes since selection. Replace only the same stable identity with a newer versioned revision (including a versioned replacement for an unversioned seed). Absent, mismatched, older/equal or unversioned candidates retain the detail. View-scoped cancellation prevents further replacement. Do not add navigation-time network acquisition or a duplicate reconciliation path.

An outlook detail represents the selected issuance, not an automatically rolling latest discussion. Keep its identity stable when the accepted collection changes. Alert revision reconciliation and selected outlook issuance are intentionally different contracts.

## Observation efficiency

The current Home query uses a sorted retained-projection population and selects the matching current record and newest display-ready fallback in memory. It is not a two-row database predicate. Explicit retention bounds the useful retained population while protecting active and fallback records (see projection retention above); the query itself does not enforce a strict total-row cap. The original query-narrowing target in #455 was replaced by this implementation; do not require a speculative rewrite without evidence.

Sample the projection-derived observation once per body evaluation, sharing the sampled value with rendering and acceptance callbacks. Record conversion can decode persisted Storm Setup enrichment; avoid repeated conversions rather than adding a competing conversion cache. Preserve payload-only updates even when revision timestamps do not change.

Avoid reading discarded transient pipeline payloads in production presentation construction: Observation registers dependencies on reads even if a later branch discards the values. Gate static-test-only reads at the call site, preserve meaningful accepted revision and activity dependencies, and avoid broader view boundaries or new caches without measurement.

The [projection sampling audit (#805)](../audits/2026-10-30-home-projection-sampling.md) and [Observation breadth audit (#810)](../audits/2026-10-30-home-observation-breadth.md) record the bounded replay and hosted-view evidence supporting these decisions. They do not establish production device latency or prove that a visible hitch was fixed. Keep measurements, fixtures, methods and limitations in those records.

## Historical rationale and evidence

The following records preserve decisions and historical validation, including later supersessions:

- [Architecture recovery](../audits/codebase-architecture-recovery.md): original ownership, identity, task boundaries, cancellation and projection transaction findings.
- [Simplification runbook](../plans/codebase-simplification-runbook.md) and [progress](../plans/codebase-simplification-progress.md): #332–336 waiter characterization, cancellation, bounded drain and explicit atomic core transaction decisions.
- [SPC map stability playbook](../plans/spc-map-ingestion-stability-playbook.md) and [progress](../plans/spc-map-ingestion-stability-progress.md): staged validation, independent domain acceptance, transactional replacement and rejection preservation. Later source changes supersede broad original empty/future-window rules.
- [Cache acceptance runbook](../plans/ingestion-cache-acceptance-runbook.md) and [progress](../plans/ingestion-cache-acceptance-progress.md): typed outcomes, coherent hot acceptance, projection acknowledgement and persistence-gated publication. [Epic #425](https://github.com/justinrooks/project-arcus/issues/425) and all nine children are closed completed; historical pending labels do not describe current status.
- [Feed-state/provenance runbook](../plans/ingestion-feed-state-provenance-runbook.md) and [progress](../plans/ingestion-feed-state-provenance-progress.md): metadata-only sidecar, acceptance generation and transport provenance. [Epic #426](https://github.com/justinrooks/project-arcus/issues/426) and all four children are closed completed.
- [Durable scheduling runbook](../plans/ingestion-durable-scheduling-runbook.md) and [progress](../plans/ingestion-durable-scheduling-progress.md): independent durable admission, interrupted-attempt recovery and per-feed fallback rationale. [Epic #423](https://github.com/justinrooks/project-arcus/issues/423) and all four children are closed completed. Historical pending states and schema references describe the original campaign, not current schema or implementation status.
- [Today state-flow runbook](../plans/today-state-flow-runbook.md) and [progress](../plans/today-state-flow-progress.md): cache roll-forward, shared visible weather, coherent partial arrival and restrained transitions. Later atomic-presentation work supersedes earlier implementation details.
- [Reactive consumers runbook](../plans/ingestion-reactive-consumers-runbook.md) and [progress](../plans/ingestion-reactive-consumers-progress.md): accepted-generation invalidation, actual retained-query implementation, explicit retention and alert revision reconciliation. [Epic #424](https://github.com/justinrooks/project-arcus/issues/424) and its five children are closed completed. #450's device traces and separate recordings do not establish every requested latency or network-count claim.
- [UI coherence runbook](../plans/ingestion-ui-coherence-runbook.md) and [progress](../plans/ingestion-ui-coherence-progress.md): atomic visible revision, independent activity and motion after state correctness. [Epic #422](https://github.com/justinrooks/project-arcus/issues/422) is closed completed; [#463](https://github.com/justinrooks/project-arcus/issues/463) was closed as a duplicate of #451, not a second implementation. [#460](https://github.com/justinrooks/project-arcus/issues/460) narrowed final validation, removing mandatory Instruments and automated physical-device orchestration. Preserve the recorded failed, incomplete and zero-test attempts alongside finalized passing evidence.
- [Today performance runbook](../plans/today-refresh-performance-runbook.md): hot priority, core-before-enrichment, and preserved ownership boundaries.
- [Background reliability runbook](../plans/background-refresh-reliability-runbook.md): background owner lifetime, cancellation, scheduler budgets and location-reuse rationale.
- [Execution policy runbook](../plans/ingestion-execution-policy-runbook.md) and [progress](../plans/ingestion-execution-policy-progress.md): explicit execution class, scoped HTTP policy, prime reuse, parallel NWS labels and deferred foreground durable reuse. [Epic #421](https://github.com/justinrooks/project-arcus/issues/421) and its five children are closed completed; the historical planned/pending labels are not current implementation status.

Representative current test definitions are in [HomeIngestionCoordinatorTests](../../Tests/UnitTests/HomeIngestionCoordinatorTests.swift), [HomeRefreshPipelineTests](../../Tests/UnitTests/HomeRefreshPipelineTests.swift), [RemoteHotAlertHandlerTests](../../Tests/UnitTests/RemoteHotAlertHandlerTests.swift), [background reuse tests](../../Tests/UnitTests/BackgroundLocationContextReusePolicyTests.swift), and [foreground reuse tests](../../Tests/UnitTests/ForegroundDurableContextReusePolicyTests.swift). Persistence regression definitions include [HomeProjectionStoreTests](../../Tests/UnitTests/HomeProjectionStoreTests.swift), [SpcProviderSyncMapProductsTests](../../Tests/UnitTests/SpcProviderSyncMapProductsTests.swift), and [WSSI accepted-store tests](../../Tests/UnitTests/WSSIAcceptedStoreTests.swift). [WSSI local retention evidence](../validation/wssi-local-retention.md) records measured workload limits. Durable metadata and transport regression definitions include [FeedStateStoreTests](../../Tests/UnitTests/FeedStateStoreTests.swift), [HTTPDataDownloaderTests](../../Tests/UnitTests/HTTPDataDownloaderTests.swift) and the Home pipeline and SPC suites above (reopen, interrupted attempts, independent admission, fallback, cancellation and deferred validity). Presentation regression definitions include [HomeViewStateTests](../../Tests/UnitTests/HomeViewStateTests.swift), [TodayContentStateTests](../../Tests/UnitTests/TodayContentStateTests.swift), [MapFeatureModelSceneTests](../../Tests/UnitTests/MapFeatureModelSceneTests.swift) and [AlertDetailReconciliationTests](../../Tests/UnitTests/AlertDetailReconciliationTests.swift). Historical ledgers record executed checks and their limitations; these links do not claim new test execution. [#346](https://github.com/justinrooks/project-arcus/issues/346) retired the universal physical-device profiling campaign without converting incomplete traces into performance evidence. Use targeted validation for concrete questions.

