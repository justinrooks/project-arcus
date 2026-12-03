---
title: Keep official Winter Impacts Overall distinct from components
author: Justinrooks
date: 2026-12-03
branch: issue-1005
touches:
  - Sources/Models/WSSI/WinterImpactsPresentation.swift
  - Sources/Features/WinterImpacts/WinterImpactsDetailView.swift
  - Tests/UnitTests/WinterImpactsPresentationTests.swift
  - docs/architecture/feature-data-contracts.md
---

## Decided
Anchor a matched Winter Impacts period on its accepted Overall classification and validity. Show independent components under that period only when both validity endpoints match. Keep each product's revision and window in Detail. Component-only relevance uses a neutral headline and explicit component severity. Escalation compares official Overall severity and strictly later actual start time.

## Tried and ruled out
The representative Day 1 Minor Overall plus Winter Weather Area component produced the same Overall revision in the quiet-hero rail and Detail. The promoted rail previously displayed a component classification, but the original quiet-hero screenshot pair had no captured accepted revision, exact location or evaluation time. The reproduced promoted-rail issue does not establish the screenshot cause.

## Watch out
The NOAA WPC deterministic Day 1–3 GIS layers agree on the five color families. Keep text as the classification and use appearance-appropriate variants for UI. Use a local calendar to interpret exclusive midnight ends. Without an assessed time zone keep absolute UTC provenance.
