---
title: Separate WSSI Today activity from cancellation drainage
author: Justinrooks
date: 2026-12-02
branch: issue-991
touches:
  - Sources/Features/Summary/PrimaryAwarenessPanel.swift
  - Sources/Features/Summary/SummaryView.swift
  - Sources/Features/WinterImpacts/WinterImpactsDetailView.swift
  - Sources/Providers/WSSI/WSSIForeground.swift
  - Tests/UITests/SkyAwareUITests.swift
  - Tests/UnitTests/WSSISyncTests.swift
  - docs/design/today.md
  - wssi-device-validation-2.txt
  - wssi-device-validation.txt
---

## Decided
WSSIForeground owns one current WSSI activity signal for Today. Seed new subscribers from current actor state and feed the existing Breathe indicator only within an eligible Winter Impacts rail. Keep activity independent of completed refresh outcomes and accepted-slot invalidation.

## Tried and ruled out
Waiting for an idle stream value after foreground replacement is already underway incorrectly requires a flicker. Check idle while cancelled work drains without replacement, then check the current active snapshot while replacement transport is gated.

## Watch out
Keep the cancelled task handle until it drains so transport does not overlap. Publish activity based on the current handle and preference admission, including on deadline, expiration, disable, and foreground preemption. A late cancellation notification must recompute current activity to avoid clearing the replacement.
