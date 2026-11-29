# SkyAware release operations

The [skyaware-release skill](https://github.com/justinrooks/Prompt_Fu/blob/main/skills/skyaware-release/SKILL.md) owns evidence-backed preparation of [CHANGELOG.md](CHANGELOG.md), derived [RELEASE_NOTES.md](RELEASE_NOTES.md) and the current [TestFlight instructions](../TestFlight/WhatToTest.en-US.txt). Read that skill for preparation, evidence baseline and formatting; this document owns local distribution boundaries. [TESTFLIGHT_NOTES.md](TESTFLIGHT_NOTES.md) is historical and remains unchanged.

## Version ownership

The owner maintains the marketing version manually in Xcode. Shipping app and widget extension must match in Debug and Release; checked-in build numbers intentionally remain 1 and Xcode Cloud assigns distributed build numbers. Test/performance target versions are independent. Validate rather than repair settings. A prepared version heading is not evidence of shipment.

## TestFlight distribution

Commit prepared artifacts before separately authorized Xcode Cloud TestFlight initiation through the App Store Connect API. Xcode Cloud reads the committed TestFlight/WhatToTest.en-US.txt; no separate metadata upload or post-build notes generator is required by the established workflow. Verify the processed build's actual What to Test field, not merely successful build initiation. The [CI hook](../ci_scripts/ci_post_xcodebuild.sh) verifies test results, not tester-note delivery.

Do not use Git tags to start new candidates. The historical [release punchlist](../docs/release-readiness-punchlist.md) recorded a temporary old Cloud tag trigger pending validation of the API replacement. The current external configuration has not been verified in this review; confirm it before relying on or removing any trigger. Changing Cloud workflows is a separate authorization.

## Public release finalization

Only after an accepted TestFlight build is live on the App Store, and with explicit publication approval, create the stable version-only tag at the actual accepted binary's source commit and publish the matching GitHub Release. These represent public releases, not TestFlight builds. Do not infer the prior public baseline from the latest tag. Preserve historical version/build headings and verify published metadata against the accepted source.

## Release evidence

Use [CI procedures](../tools/ci/README.md), [installation security](../docs/security/installation-enrollment.md) and change-specific validation. Physical-device or accessibility smoke is targeted to material risk, not a universal retired profiling campaign. Backend deployment, consent ordering, notification delivery and App Store state need their own evidence; past checked launch drills do not certify current protocols. Keep user-facing claims within [North Star](../docs/product/north-star.md), [Brand and Voice](../docs/brand/brand-and-voice.md) and [legal documents](../legal/).
