---
title: Keep same-cell assessment history separate from current Today weather
author: Justinrooks
date: 2026-12-04
branch: issue-1029
touches:
  - Sources/App/HomeView+PresentationState.swift
  - Sources/App/HomeView.swift
  - Sources/App/HomeVisibleRevision.swift
  - Sources/App/SkyAwareApp.swift
  - Sources/App/TodayTabView.swift
  - Sources/Features/Summary/PrimaryAwarenessPanel.swift
  - Sources/Features/Summary/PrimaryAwarenessPresentation.swift
  - Sources/Features/Summary/SummaryView.swift
  - Sources/Features/WinterImpacts/WinterImpactsDetailView.swift
  - Sources/Infrastructure/Location/LocationSession.swift
---

## Decided
Accept the new point immediately. Use uninterrupted display-cell membership and the location authority cutoff only to bound explicitly historical placemark, Fire, and Winter Impacts context. Keep original observation and source deadlines and require each replacement to prove its own applicability. Today and Winter Detail share the Winter Impacts projection.

## Tried and ruled out
Gated simulator characterization reproduced Fire losing its point value and Winter Impacts losing its rail while a different point in the same cell was resolving. Equivalent and polygon-crossing fixtures resolved independently. The hosted timings supported a presentation handoff and did not justify changing ingestion scheduling or caching. Fire's accessible category is its label and the risk detail is its value.

## Watch out
A Fire offer can complete before SwiftData observation catches up. Check the committed record against the exact observation and active source. A cell exit or permission reset can be missed by observers of a coalesced stream, so preserve the provider's uninterrupted-cell boundary and the session's evidence cutoff. Historical evidence cannot decide the current hero, quiet, or notifications. Simulator UI fixtures establish rendering and navigation with controlled inputs. Physical comparison was deferred.
