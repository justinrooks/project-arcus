---
title: Retire a same-point WSSI failure when its retry begins
author: Justinrooks
date: 2026-12-10
branch: issue-1074
touches:
  - Sources/Features/WinterImpacts/WinterImpactsDetailView.swift
  - Tests/UnitTests/WinterImpactsPresentationTests.swift
---

## Decided
Today owns Winter Impacts read readiness in its existing scope. Starting an eligible read invalidates any prior terminal failure for the same accepted observation. An attempt that returns no replacement keeps the unassessed hero pending unless applicable accepted evidence already supplies its meaning.

## Tried and ruled out
Relying on the in-flight marker alone hid the old failure only until a held retry finished. The deterministic same-point regression reproduced Quiet Weather at that boundary under both eventual settlement outcomes.

## Watch out
Do not clear readiness only on successful publication. Keep existing per-read identity cleanup, eligible-observation checks, and the WSSI service's success and error supersession fences.
