---
title: Bridge Winter Impacts reassessment with uninterrupted point evidence
author: Justinrooks
date: 2026-12-03
branch: issue-1018
touches:
  - Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift
  - Sources/App/HomeView.swift
  - Sources/Features/WinterImpacts/WinterImpactsDetailView.swift
  - Sources/Infrastructure/Location/LocationSession.swift
  - Sources/Models/WSSI/WinterImpactsPresentation.swift
  - Sources/Providers/WSSI/WSSIForeground.swift
  - Tests/UnitTests/HomeRefreshPipelineTests.swift
  - Tests/UnitTests/WSSISyncTests.swift
  - Tests/UnitTests/WinterImpactsPresentationTests.swift
  - docs/architecture/feature-data-contracts.md
---

## Decided
Today and Winter Impacts Detail share applicability. A newer capture can keep a frozen accepted WSSI assessment visible when LocationSession proves the same uninterrupted exact point and the original capture is still fresh. Current source validity, the WSSI preference revision, and the service's exact-observation publication fences still govern the handoff.

## Tried and ruled out
A disk-backed WSSIForeground test suspended a replacement at the final location check. Changing only the observation timestamp produced Quiet Weather, a missing rail, and off-location Detail before the same Major result returned. This reproduced the semantic path under controlled inputs. H3 equality alone would also reuse old results across a real polygon boundary and is insufficient.

## Watch out
Use the original capture deadline in both timelines. Movement followed by a return, a location authority reset, and a rapid Winter Impacts opt-out/opt-in can invalidate retained evidence even if the latest coordinates match. The TraiI conflict scanner matched nearby words from unrelated Fire and WSSI notes; check the actual invariants and native test evidence before treating a lexical match as a regression.
