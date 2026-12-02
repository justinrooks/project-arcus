---
title: Keep Today location selected when Fire is unavailable
author: Justinrooks
date: 2026-12-02
branch: issue-978
touches:
  - Sources/App/HomeRefreshPolicies.swift
  - Sources/App/HomeView+PresentationState.swift
  - Sources/App/HomeView.swift
  - Sources/Infrastructure/Location/LocationSession.swift
  - Tests/UnitTests/HomeRefreshPipelineTests.swift
  - docs/architecture/ingestion-and-state.md
  - wssi-device-validation-2.txt
  - wssi-device-validation.txt
---

## Decided
Today uses the latest usable accepted location for its display and regional cache eligibility while context resolves. Its age limit for point-assessment eligibility is separate. A Fire source loss or expiry can change the Fire value without restoring the previous location or its regional weather.

## Tried and ruled out
Using a non-nil Fire risk as the location anchor passed while Fire had proof. The expiry regression showed that the previous cell resurfaced as soon as Fire lost proof.

## Watch out
The legacy foreground fallback test alone cannot verify the guarded Today path. Run the same transport and Day 1 deferral cases with the Fire assessment repo, durable Fire projection, and current Today reducer. Check the stored revision against the accepted source.
