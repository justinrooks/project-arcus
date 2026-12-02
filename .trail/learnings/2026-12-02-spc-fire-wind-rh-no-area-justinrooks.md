---
title: SPC Fire Wind/RH no-area samples carry a dated sentinel
author: Justinrooks
date: 2026-12-02
branch: issue-977
touches:
  - wssi-device-validation-2.txt
  - wssi-device-validation.txt
---

## Decided
NWSI 10-401 sections 10.1 and 10.3.4 establish the Day 1 lower-48 product domain and Wind/RH categories. Seven archived SPC Wind/RH issues (2026-11-25 through 2026-12-01, 1700 UTC validity starts) encode no areas as a dated DN 0 No Areas sentinel with explicitly empty geometries. Samples from 2026-05-17 and 2026-06-25 contain dated material polygons. These are available as products/fire_wx/2026/day1fw_YYYYMMDD_1700_windrh.lyr.geojson on SPC.

## Tried and ruled out
The SPC product overview, GIS index and NWS product instruction did not establish that an HTTP-successful feature collection with no features and no source dates is an issued no-area forecast. The app's existing acceptance path and synthetic fixtures establish app compatibility behavior. They provide no independent source guarantee.

## Watch out
Do not use the dated sentinel as evidence for undated empty transport responses. Keep exact-point geographic evidence independent of the local polygon miss. Issue #977 requires the coverage decision before the guarded #978 cutover.
