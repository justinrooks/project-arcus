---
title: Keep nearby Today placemark history anchored to the naming capture
author: Justinrooks
date: 2026-12-10
branch: issue-1076
touches:
  - Sources/App/HomeView+PresentationState.swift
  - Sources/App/HomeView.swift
  - Sources/App/TodayTabView.swift
  - Sources/Features/Summary/SummaryStatus.swift
  - Sources/Features/Summary/SummaryView.swift
  - Sources/Providers/Location/LocationProvider.swift
  - Tests/UnitTests/LocationProviderTests.swift
  - docs/architecture/location-and-lifecycle.md
  - docs/design/today.md
---

## Decided
For #1076, the Today header can keep the last resolved place name while an eligible nearby fix resolves, using Breathe and explicit VoiceOver wording. Bound retention by displacement under 0.1 mi from the named fix, uninterrupted display-cell and location authority, and the existing original five-minute window.

## Tried and ruled out
The 1,650 m location throttle is not evidence of place identity. Comparing consecutive unnamed fixes permits drift. Exact-coordinate name reuse is not new naming proof and must not renew the history timestamp. A disk-restored label without naming provenance cannot seed nearby history.

## Watch out
Inspect the first accepted event in movement tests before an empty geocode can erase mistakenly resurrected history. This radius and activity are display-only. Preserve point assessment, presence, and notification authority independently.
