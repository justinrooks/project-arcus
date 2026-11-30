---
title: Revalidate missing foreground Fire and publish the accepted value
author: Justinrooks
date: 2026-11-30
branch: main
touches:
  - Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift
  - Sources/App/HomeVisibleRevision.swift
  - Sources/Providers/SPC/SpcProvider+Syncing.swift
  - Tests/UnitTests/HomeRefreshPipelineTests.swift
---

## Decided
Automatic foreground work checks the resolved Home projection for Fire Risk. A missing value can request current SPC map revalidation through the existing provider single flight and bypass its cooldown. Only an accepted, network-backed Fire response authorizes the repaired projection. Existing Fire values keep ordinary admission.

## Tried and ruled out
A gated origin-to-destination regression reproduced settled nil Fire after foreground activation. A second case proved Fire could already be durably saved and still be hidden when Day 1 deferred and both existing core timestamps remained equal. The focused Home and SPC suites passed the live, revalidated, local-cache, error-fallback and retained-Day-1 cases with the correction.

## Watch out
A bare point query cannot prove an accepted all-clear. Repaired Fire may promote the same-key visible core when the persisted record is newer and retains the same accepted convective source and weather marker. Do not advance Day 1 acceptance timestamps to express this Fire-only recovery. Trail 0.22 lexical matches around query clear and retained effective source describe the safeguards under test.
