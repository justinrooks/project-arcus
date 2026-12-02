---
title: Separate forecast acceptance from point assessment and publication
author: Justinrooks
date: 2026-12-02
branch: issue-974
touches:
  - docs/architecture/feature-data-contracts.md
  - docs/architecture/ingestion-and-state.md
  - docs/architecture/location-and-lifecycle.md
  - wssi-device-validation-2.txt
  - wssi-device-validation.txt
---

## Decided
The forecast ownership section in Ingestion and State documents WSSI's independent product/day slots, the coherent SPC Day 1 revision, and the independent Fire pilot. The root instructions lead through Location and Lifecycle to that section.

## Tried and ruled out
The documentation check flagged word overlap with earlier rejected runtime approaches. This change describes ownership and preserves those runtime boundaries.

## Watch out
PR #972 covers network-backed foreground Fire recovery. Reassessing retained Fire on same-key movement and fencing the result through commit and publication are later pilot guarantees.
