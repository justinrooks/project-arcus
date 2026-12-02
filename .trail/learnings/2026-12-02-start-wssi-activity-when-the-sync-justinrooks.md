---
title: Start WSSI activity when the sync workload starts
author: Justinrooks
date: 2026-12-02
branch: issue-991
touches:
  - Sources/Features/Summary/PrimaryAwarenessPanel.swift
  - Sources/Features/Summary/SummaryView.swift
  - Sources/Features/WinterImpacts/WinterImpactsDetailView.swift
  - Sources/Providers/WSSI/WSSIForeground.swift
  - Sources/Providers/WSSI/WSSISync.swift
  - Tests/UITests/SkyAwareUITests.swift
  - Tests/UnitTests/WSSISyncTests.swift
  - docs/design/today.md
  - wssi-device-validation-2.txt
  - wssi-device-validation.txt
---

## Decided
WSSISync signals workload start to WSSIForeground once the new workload owns acquisition. The actor checks refresh identity and current preference admission before showing activity.

## Tried and ruled out
The outer refresh task can return after its waiter is cancelled while WSSISync still holds a request. A queued outer task can therefore exist with no applicable acquisition.

## Watch out
Test idle before releasing the gated request from the prior run. The sync actor serializes transport ownership. Activity tests can then observe the replacement while its own request is gated.
