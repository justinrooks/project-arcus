---
title: Commit independent Fire proof at the accepted observation
author: Justinrooks
date: 2026-12-02
branch: issue-978
touches:
  - Sources/App/HomeRefreshPolicies.swift
  - Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift
  - Sources/App/HomeView+PresentationState.swift
  - Sources/App/HomeView.swift
  - Sources/App/HomeVisibleRevision.swift
  - Sources/App/SkyAwarePersistentStoreBootstrap.swift
  - Sources/Infrastructure/Location/LocationSession.swift
  - Sources/Models/Home/HomeProjection.swift
  - Sources/Providers/Location/LocationProvider.swift
  - Sources/Repos/HomeProjectionStore.swift
---

## Decided
Today reads the committed Fire point projection independently of the regional Home row. Match the observation identity and accepted SPC revision again before save. Serialize the synchronous save with provider acceptance and Fire source replacement. The reducer validates the same capture, current revision and time before displaying the value.

## Tried and ruled out
Regional projection modification time can advance without proving a new Fire value. Requiring weather or Day 1 timestamps to advance hides independently accepted Clear and Critical updates. Using the Home key or coordinates alone also gives the wrong answer when movement stays within one cell or returns to the original coordinates.

## Watch out
A qualified undated empty can be committed only with the UUID from the accepting execution and remains displayable only for the same observation in that process. Regionally scoped data remains durable and can be selected once it matches the new point's cell. The guarded local Fire commit does not trigger a new Fire acquisition on movement. Widget, awareness and notification consumers have separate follow-up issues.
