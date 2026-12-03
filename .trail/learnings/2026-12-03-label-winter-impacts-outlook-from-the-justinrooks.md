---
title: Label Winter Impacts outlook from the applicable impact window
author: Justinrooks
date: 2026-12-03
branch: issue-1005
touches:
  - Sources/Models/WSSI/WinterImpactsPresentation.swift
  - Tests/UnitTests/WinterImpactsPresentationTests.swift
---

## Decided
Use the rail product's validity to label a Winter Impacts outlook tile. When no relevant product anchors the impact, use retained Overall validity as provenance.

## Tried and ruled out
Provenance-first labeling showed the wrong start date for a future component when a retained Overall slot had expired or its coverage was unverified.

## Watch out
Preserve each product's independent revision and validity. A matched Overall remains the rail product, so its label still uses official Overall validity.
