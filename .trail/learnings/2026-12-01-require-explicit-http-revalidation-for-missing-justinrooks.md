---
title: Require explicit HTTP revalidation for missing Fire recovery
author: Justinrooks
date: 2026-12-01
branch: fix/foreground-fire-risk
touches:
  - Sources/Clients/SpcClient.swift
  - Sources/Providers/SPC/SpcProvider+Syncing.swift
  - Tests/UnitTests/SpcProviderSyncMapProductsTests.swift
---

## Decided
Fire recovery requests explicit HTTP revalidation for the Fire GeoJSON in the existing single-flight map batch. The Fire request bypasses the local HTTP cache, asks intermediaries to revalidate, and uses the existing network-backed acceptance guard. Other products use normal transport.

## Tried and ruled out
Bypassing the SPC provider cooldown alone still returned a fresh local HTTP cache response. The pre-fix test returned cache-only Fire and no explicit HTTP request. The focused regression proves the route through the real SPC client with a stub HTTP transport and checks success and failure.

## Watch out
A provider cooldown and URLSession cache admission are separate controls. The explicit transport policy uses the exact URL and suppresses cache fallback. Test the policy and the response provenance at the HTTP boundary, with ordinary refresh and other products as controls.
