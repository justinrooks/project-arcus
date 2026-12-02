---
title: Preserve Fire acquisition and foreground ownership when coalescing
author: Justinrooks
date: 2026-12-02
branch: issue-977
touches:
  - Sources/App/HomeRefreshV2/HomeIngestionCoordinator.swift
  - Sources/App/HomeRefreshV2/HomeRefreshTrigger.swift
  - Tests/UnitTests/HomeRefreshPipelineTests.swift
  - wssi-device-validation-2.txt
  - wssi-device-validation.txt
---

## Decided
An active Home plan satisfies an ordinary refresh only if it independently offers Fire acquisition when requested. Foreground point-only assessments coalesce in their own pending slot in the existing serial coordinator. Ordinary work keeps priority and retains its execution mode and budget.

## Tried and ruled out
With retained Fire, activation joined a movement-only run and made zero Fire sync calls. In both arrival orders, pending foreground point assessment merged into background movement and failed with its controlled expired deadline. The regression fixtures use the actual Home executor and assessment delivery boundary.

## Watch out
Waiters for the deferred foreground slot need a later run number when ordinary work starts. Keep cancellation and supersession scoped to the owning slot so a background receipt or a superseded point cannot hold or retire the other slot. An independent acquisition offer still goes through normal admission.
