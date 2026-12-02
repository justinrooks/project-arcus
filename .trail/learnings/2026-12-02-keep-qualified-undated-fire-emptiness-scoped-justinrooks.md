---
title: Keep qualified undated Fire emptiness scoped to its acceptance
author: Justinrooks
date: 2026-12-02
branch: issue-977
touches:
  - Sources/App/Dependencies.swift
  - Sources/App/HomeRefreshV2/HomeIngestionCoordinator.swift
  - Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift
  - Sources/App/HomeRefreshV2/HomeRefreshTrigger.swift
  - Sources/App/SkyAwareApp.swift
  - Sources/Features/Background/BackgroundLocationChangeHandler.swift
  - Sources/Infrastructure/Location/LocationSession.swift
  - Sources/Interfaces/SPC/SpcSyncing.swift
  - Sources/Providers/SPC/SpcProvider+Syncing.swift
  - Sources/Providers/SPC/SpcProvider.swift
---

## Decided
For #977, a structurally valid, network-backed Wind/RH feature collection with no features is a confirmed empty outlook under SkyAware's existing compatibility convention. At an exactly covered point it can supply clear only in the accepting execution, with the UUID returned by the actual save. NWSI 10-401 supplies the lower-48 domain. The offline geographic input is a conservative subset of the April 16, 2026 NWS fire-zone footprint.

## Tried and ruled out
SPC archive samples independently establish the dated No Areas sentinel, which is reusable only during its source window. The archive evidence does not independently establish the undated encoding. A cooldown skip, later movement, or cold hydration does not get accepting authority from the stored UUID.

## Watch out
Assessing retained geometry is independent of acquisition. During an accepted move with effective Fire, due convective maps can sync without requesting Fire. The receiving projection commit boundary carries Fire candidates until #978 adds save-time and publication fences.
