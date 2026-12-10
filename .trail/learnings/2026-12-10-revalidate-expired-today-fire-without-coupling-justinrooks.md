---
title: Revalidate expired Today Fire without coupling Map or alert cadence
author: Justinrooks
date: 2026-12-10
branch: issue-1076
touches:
  - Sources/App/HomeRefreshPipeline.swift
  - Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift
  - Sources/App/HomeRefreshV2/HomeRefreshTrigger.swift
  - Sources/App/HomeView.swift
  - Sources/App/HomeVisibleRevision.swift
  - Sources/Interfaces/SPC/SpcSyncing.swift
  - Sources/Providers/SPC/SpcProvider+Syncing.swift
  - Sources/Repos/SpcMapBatchPersistenceRepo.swift
  - Tests/UnitTests/HomeRefreshPipelineTests.swift
  - docs/architecture/feature-data-contracts.md
---

## Decided
Today expires Fire at the accepted dated Wind/RH EXPIRE and independently offers a Fire-only foreground revalidation for an eligible point. The rollover accepts only a dated successor against the same expired predecessor under the Fire save lock. A cancelled foreground point attempt does not cancel publication of an already committed source generation.

## Tried and ruled out
A deterministic replay reproduced unavailable until another Fire-capable refresh while a healthy successor existed. The normal session tick is alerts-only and a standalone location offer just reads retained Fire. Extending the old outlook or blocking normal Map acquisition on an obsolete Today request would violate their independent authority and lifetime.

## Watch out
Source and exact-point commits are separate. Reattach or retry retained assessment if the successor source was committed before delivery stopped; do not refetch or consume a background risk transition to repair Today. Throttle retries by revision rather than suppressing a new expiry.
