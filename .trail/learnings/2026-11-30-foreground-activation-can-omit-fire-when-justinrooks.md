---
title: Foreground activation can omit Fire when SPC maps are fresh
author: Justinrooks
date: 2026-11-30
branch: main
touches:
  - Sources/App/HomeRefreshV2/HomeIngestionExecutor.swift
  - Sources/App/HomeRefreshPipeline.swift
  - Sources/Repos/HomeProjectionStore.swift
  - Tests/UnitTests/HomeRefreshPipelineTests.swift
---

## Decided
A deterministic investigation reproduced an adjacent Fire projection failure with a fresh national SPC sidecar, effective accepted Day 1 data, and a new Today projection key. Foreground activation skipped map sync, committed destination Storm and Severe all-clear, and left Fire nil. The hero resolved unavailable. An explicit foreground location-change control and a manual refresh both committed Fire clear without changing SPC Fire acceptance. The temporary probe was removed.

## Tried and ruled out
The replay used real SPC and Home persistence with scripted transport and a fake location session. It needed no Day 1 rejection or deferral, and both historical movement fixtures still passed. It did not establish the iPhone incident's trigger ordering or source outcome.

## Watch out
Distinguish no map outcome from a provider cooldown result of skipped and from Fire rejection. Foreground activation can publish an accepted core and resolve the location key while Fire remains missing. When reproducing on device, correlate automatic and manual runs with the destination projection and verify whether a deferred location refresh ran. A bare Fire point result of clear does not by itself prove accepted source coverage.
