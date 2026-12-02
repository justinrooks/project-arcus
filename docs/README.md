# SkyAware Knowledge Index

Use this index to locate the knowledge relevant to work in SkyAware. [README.md](../README.md) introduces the project; [AGENTS.md](../AGENTS.md) and [Sources/AGENTS.md](../Sources/AGENTS.md) define repository and app-layer working requirements.

## Product, Brand, and Design

| Knowledge | Starting point |
| --- | --- |
| Product identity, behavioral expectations, and meteorological meaning | [North Star](product/north-star.md) |
| Brand identity, vocabulary, and user-facing communication | [Brand and Voice](brand/brand-and-voice.md) |
| Visual and interaction design, surface contracts, and acceptance | [Design System](design/README.md) |
| Visual reference and issue evidence | [Screenshots](images/) |

Product meaning belongs to North Star, communication to Brand, and visual and interaction decisions to Design. Screenshots are reference material, not exact implementation authority unless explicitly specified.

## Engineering and Integrations

| Knowledge | Starting point |
| --- | --- |
| Client architecture and runtime orientation | [Client architecture](architecture/README.md) |
| Ingestion, acceptance, persistence, freshness and reactive presentation | [Ingestion and State](architecture/ingestion-and-state.md) |
| Storm Setup, AQI, WSSI, SPC Map, widgets and App Intents | [Feature Data Contracts](architecture/feature-data-contracts.md) |
| Worked examples of local forecast assessment | [Fire](architecture/ingestion-and-state.md#fire-point-assessment-pilot), [WSSI](architecture/feature-data-contracts.md#wssi-and-winter-impacts) |
| Location observations, context, presence and background lifecycle | [Location and Lifecycle](architecture/location-and-lifecycle.md) |
| Local notification evaluation, delivery ownership and remote navigation | [Notifications](architecture/notifications.md) |
| Installation credentials, consent, and protocol safeguards | [Installation enrollment](security/installation-enrollment.md) |
| Independent defect review | [Shared SkyAware reviewer](https://github.com/justinrooks/Prompt_Fu/blob/main/agents/skyaware-reviewer.toml) |
| Shared principles and reusable capabilities | [Prompt_Fu knowledge index](https://github.com/justinrooks/Prompt_Fu/blob/main/docs/README.md) |
| Cross-system ownership and backend evolution | [Arcus ecosystem](https://github.com/justinrooks/Prompt_Fu/blob/main/docs/arcus/README.md) |

The client architecture overview describes current composition and ownership. The installation document owns current client credentials, consent revisions, transfer admission and known security gaps. Verify current behavior against source, tests, contracts, and accepted decisions. Do not interpret a repository's configured integration as proof of live deployment.

## Operations, Validation, and Evidence

| Knowledge | Starting point |
| --- | --- |
| Local regression, performance, and UI navigation validation | [CI and test-lane procedures](../tools/ci/README.md) |
| Location lifecycle and presence | [Presence lifecycle validation](validation/location-presence-lifecycle.md) |
| Location enrichment and timing | [Enrichment timing](validation/location-enrichment-timing.md) |
| WSSI persistence and retention | [Local retention](validation/wssi-local-retention.md) |
| WSSI physical-device observations | [Integrated device run](validation/wssi-integrated-device-run.md) |
| Logging categories | [Logger extension](../Sources/Utilities/Extensions/Logger+Extension.swift) |
| Recurring audits | [Bug scan](audits/weekly-bug-scan.md), [contract drift](audits/weekly-contract-drift-audit.md), [performance](audits/weekly-performance-audit.md), [test gaps](audits/weekly-test-gap-audit.md) |
| Measured evidence and historical investigations | [Audits](audits/) |

Keep deterministic, simulator UI, physical-device, and measurement evidence distinct. An investigation describes the source and conditions it examined, not necessarily current behavior.

## Release, Marketing, and Legal

- [Release operations](../release/README.md): local distribution and public-release boundaries.

- [Changelog](../release/CHANGELOG.md): canonical user-impacting release history.
- [Release notes](../release/RELEASE_NOTES.md): derived public-facing release notes.
- [TestFlight](../TestFlight/): current tester instructions and related artifacts.
- [Retained App Store listing](marketing/app-store-listing.md) and [listing history](marketing/app-store-history.md): marketing copy and historical context; verify actual publication state separately.
- [Legal documents](../legal/): terms, privacy policy, and EULA.
- [Release preparation skill](https://github.com/justinrooks/Prompt_Fu/blob/main/skills/skyaware-release/SKILL.md): shared release workflow. Preparing release artifacts is distinct from publishing or initiating a build.

## Historical and Campaign Material

Retired documents retain their original paths, evidence and rationale. They are not active implementation instructions, current status ledgers or blanket release gates. Follow the notice in each record to current authority; use GitHub issues and PRs for work status and change-specific evidence.

- [Campaign plans and progress](plans/) and [archived runbooks](runbooks/archive/).
- [Original app summary](codebase/skyaware-app-summary.md), [earlier risks and decisions](codebase/skyaware-app-risks-decisions.md), and [architecture recovery audit](audits/codebase-architecture-recovery.md).
- [Historical Signal notification investigation](architecture/timely-notifications-strategy.md): pending reconciliation in Signal, not current backend authority.
- [Design consolidation audit](design/branding-consolidation-report.md), [retired review checklist](code_review.md), [historical lessons](../tasks/lessons.md), [launch punchlist](release-readiness-punchlist.md), and [superseded marketing copy](marketing/app_store_docs.md).

Consult only when relevant to a specific historical decision or evidence question. Resolve earlier claims against current source and accepted decisions; old incomplete measurements remain incomplete.

## Knowledge Ownership

Keep SkyAware-specific product design, client architecture, domain invariants, and operational procedures here. Keep shared engineering guidance and cross-system decisions in Prompt_Fu; keep backend implementation, scientific methodology, and owned wire contracts with their owning repositories.

Prefer links to canonical knowledge rather than copies. Distinguish implemented behavior, deployment evidence, accepted decisions, proposals, and historical records. When transferring knowledge, establish destination authority before retiring the original.
