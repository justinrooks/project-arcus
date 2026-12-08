//
//  SkyAwareUITests.swift
//  SkyAwareUITests
//
//  Created by Justin Rooks on 7/3/25.
//

import XCTest

final class SkyAwareUITests: XCTestCase {
    private let sharedDefaultsSuiteName = "com.justinrooks.skyaware"
    private let reliabilityAskCountKey = "fb016.locationReliability.askCount"
    private let reliabilityLastImpressionKey = "fb016.locationReliability.lastCountedRailImpressionAt"
    private let reliabilityLastCountedDayKey = "fb016.locationReliability.lastCountedQualifyingDay"
    private let reliabilitySuppressedDayKey = "fb016.locationReliability.lastSuppressedQualifyingDay"

    override func setUpWithError() throws {
        continueAfterFailure = false
        resetSharedLaunchState()
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testUnavailableStorageShowsExplicitRetryInsteadOfConditionsLoading() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_STORAGE_UNAVAILABLE"] = "1"
        app.launch()

        let retry = app.buttons["startup-retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Unable to open SkyAware"].exists)
        XCTAssertFalse(app.staticTexts["Getting your conditions ready"].exists)
        retry.tap()
        XCTAssertTrue(retry.exists)
        XCTAssertTrue(app.staticTexts["Unable to open SkyAware"].exists)
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }

    @MainActor
    func testTabNavigationLoadsEachPrimaryView() throws {
        let app = XCUIApplication()
        app.launch()

        completeOnboardingIfNeeded(in: app)
        dismissBlockingSheetsIfNeeded(in: app)

        let todayTab = app.tabBars.buttons["Today"]
        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected Today tab to exist after launch.")

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()
        XCTAssertTrue(app.navigationBars["Active Alerts"].waitForExistence(timeout: 10), "Expected Alerts view to load.")

        let mapTab = app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 10), "Expected Map tab to exist.")
        mapTab.tap()
        XCTAssertTrue(app.buttons["Map layers"].waitForExistence(timeout: 10), "Expected Map view content to load.")

        let outlooksTab = app.tabBars.buttons["Outlooks"]
        XCTAssertTrue(outlooksTab.waitForExistence(timeout: 10), "Expected Outlooks tab to exist.")
        outlooksTab.tap()
        XCTAssertTrue(app.navigationBars["Convective Outlooks"].waitForExistence(timeout: 10), "Expected Outlooks view to load.")

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Expected Settings tab to exist.")
        settingsTab.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "Expected Settings view to load.")
    }

    @MainActor
    func testWinterImpactsDiscoveryPersistsDismissalAndEnablement() {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
            app.launchEnvironment["UI_TESTS_RESET_ONBOARDING"] = "1"
            app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
            app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
            app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
            app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = appearance
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
            app.launch()

            let scroll = app.scrollViews["summary-scroll"]
            XCTAssertTrue(scroll.waitForExistence(timeout: 10))
            let awareness = app.descendants(matching: .any)["summary-primary-awareness"].firstMatch
            XCTAssertTrue(awareness.waitForExistence(timeout: 10))
            let explore = app.buttons["winter-impacts-explore"]
            for _ in 0..<12 where !explore.isHittable { scroll.swipeUp() }
            XCTAssertTrue(explore.isHittable)
            XCTAssertEqual(explore.label, "Explore Winter Impacts")
            attachScreenshot(app, named: "winter-impacts-discovery-\(appearance)")
            explore.tap()
            let explanation = app.alerts["Winter Impacts"]
            XCTAssertTrue(explanation.buttons["Turn On"].waitForExistence(timeout: 5))
            explanation.buttons["Cancel"].tap()
            XCTAssertTrue(explore.exists)

            let shouldEnable = appearance == "dark"
            if shouldEnable {
                explore.tap()
                explanation.buttons["Turn On"].tap()
            } else {
                let dismiss = app.buttons["winter-impacts-dismiss"]
                if !dismiss.isHittable { scroll.swipeUp() }
                XCTAssertEqual(dismiss.label, "Dismiss introduction")
                dismiss.tap()
            }
            XCTAssertTrue(explore.waitForNonExistence(timeout: 5))

            app.terminate()
            app.launchEnvironment.removeValue(forKey: "UI_TESTS_RESET_ONBOARDING")
            app.launch()
            XCTAssertTrue(awareness.waitForExistence(timeout: 10))
            XCTAssertFalse(explore.exists)
            app.tabBars.buttons["Settings"].tap()
            let toggle = app.switches["settings-winter-impacts-toggle"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 10))
            XCTAssertEqual(toggle.value as? String, shouldEnable ? "1" : "0")
            app.terminate()
        }
    }

    @MainActor
    func testWinterImpactsDetailOpensOnSelectedDayAndSwitchesProducts() {
        for appearance in ["light", "dark"] {
            verifyWinterImpactsDetail(appearance: appearance)
        }
    }

    @MainActor
    func testWinterImpactsDetailRollsOverAtSourceExpiry() {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_DETAIL"] = "1"
        app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_ROLLOVER"] = "1"
        app.launch()

        let entry = app.buttons["Open rollover forecast"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        let first = app.buttons["winter-outlook-day-1"]
        let next = app.buttons["winter-outlook-day-2"]
        let hero = app.staticTexts["winter-classification-Overall_Impact"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.isSelected)
        XCTAssertEqual(hero.label, "Major Impacts")
        XCTAssertTrue(next.exists)
        XCTAssertFalse(next.isSelected)
        attachScreenshot(app, named: "winter-outlook-before-source-expiry")

        XCTAssertTrue(first.waitForNonExistence(timeout: 22))
        XCTAssertTrue(next.isSelected)
        XCTAssertEqual(hero.label, "Minor Impacts")
        XCTAssertTrue(app.descendants(matching: .any)["winter-outlook-unavailable-2"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["winter-outlook-unavailable-3"].exists)
        attachScreenshot(app, named: "winter-outlook-after-source-expiry")
    }

    @MainActor
    func testTodayHandoffAfterForegroundLocationReassessment() {
        for scenario in ["equivalent", "crossing"] {
            let app = XCUIApplication()
            app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
            app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
            app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
            app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
            app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_DETAIL"] = "1"
            app.launchEnvironment["UI_TESTS_LOCATION_REASSESSMENT"] = scenario
            app.launch()

            let arm = app.buttons["Arm reassessment"]
            let scroll = app.scrollViews["summary-scroll"]
            let hero = app.buttons["summary-primary-awareness"]
            let rail = app.buttons["summary-winter-impacts-rail"]
            let fire = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Fire Risk")).firstMatch
            let lastPlace = app.staticTexts["Last resolved · Test area"]
            XCTAssertTrue(arm.waitForExistence(timeout: 10))
            XCTAssertTrue(hero.label.contains("Tornado Watch"))
            XCTAssertTrue(rail.exists)
            arm.tap()
            XCUIDevice.shared.press(.home)
            app.activate()

            let resolveFire = app.buttons["Resolve Fire"]
            XCTAssertTrue(resolveFire.waitForExistence(timeout: 10))
            XCTAssertTrue(hero.label.contains("Severe Thunderstorm Warning"))
            XCTAssertTrue(lastPlace.exists)
            XCTAssertTrue((fire.value as? String)?.contains("Last resolved") == true)
            XCTAssertTrue(rail.label.contains("Previous location"))

            resolveFire.tap()
            XCTAssertFalse((fire.value as? String)?.contains("Last resolved") == true)
            XCTAssertTrue(lastPlace.exists)
            XCTAssertTrue(rail.label.contains("Previous location"))
            app.buttons["Resolve place"].tap()
            XCTAssertFalse(lastPlace.exists)
            let expectedPlace = scenario == "crossing" ? "New test area" : "Test area"
            XCTAssertTrue(app.staticTexts[expectedPlace].exists)
            scrollToWinterRail(rail, in: scroll)
            XCTAssertTrue(rail.isHittable)
            attachScreenshot(app, named: "reassessment-previous-winter-\(scenario)")
            rail.tap()

            let previousNotice = app.staticTexts["Last resolved forecast for the previous location."]
            XCTAssertTrue(previousNotice.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["winter-outlook-day-1"].isSelected)
            app.buttons["Resolve winter"].tap()
            XCTAssertTrue(previousNotice.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["winter-outlook-day-1"].isSelected)
            let overall = app.staticTexts["winter-classification-Overall_Impact"]
            XCTAssertEqual(overall.label, scenario == "crossing" ? "Impact unknown" : "Major Impacts")
            attachScreenshot(app, named: "reassessment-resolved-detail-\(scenario)")
            app.terminate()
        }
    }

    @MainActor
    func testWinterImpactsRailOpensComponentOnlyDay() {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
            app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
            app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
            app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
            app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_DETAIL"] = "1"
            app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_RAIL"] = "1"
            app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_ACTIVITY"] = "1"
            app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = appearance
            if appearance == "dark" {
                app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            }
            app.launch()

            let hero = app.buttons["summary-primary-awareness"]
            XCTAssertTrue(hero.waitForExistence(timeout: 10))
            XCTAssertTrue(hero.label.contains("Severe Thunderstorm Warning"))
            let severe = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Severe Risk")).firstMatch
            let fire = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Fire Risk")).firstMatch
            XCTAssertTrue(severe.exists)
            XCTAssertTrue(fire.exists)

            let scroll = app.scrollViews["summary-scroll"]
            let rail = app.buttons["summary-winter-impacts-rail"]
            scrollToWinterRail(rail, in: scroll)
            XCTAssertTrue(rail.isHittable)
            XCTAssertGreaterThan(rail.frame.minY, fire.frame.maxY)
            XCTAssertFalse(rail.label.contains("Day 2"))
            XCTAssertTrue(rail.label.contains("Winter Impacts Possible"))
            XCTAssertTrue(rail.label.contains("Snow accumulation"))
            XCTAssertTrue(rail.label.contains("Major"))
            XCTAssertTrue(rail.label.contains("Later: Minor Impacts"))
            XCTAssertFalse(rail.label.contains("Higher impact"))
            if rail.frame.maxY > scroll.frame.maxY - 16 {
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            }
            XCTAssertTrue(rail.isHittable)
            let activity = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Refreshing Winter Impacts"))
            let toggleRefresh = app.buttons["Toggle refresh"]
            XCTAssertFalse(activity.firstMatch.exists)
            toggleRefresh.tap()
            XCTAssertTrue(activity.firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(activity.count, 1)
            attachScreenshot(app, named: "winter-impacts-rail-active-\(appearance)")
            toggleRefresh.tap()
            XCTAssertTrue(activity.firstMatch.waitForNonExistence(timeout: 5))
            XCTAssertTrue(rail.label.contains("Major"))
            attachScreenshot(app, named: "winter-impacts-rail-unchanged-\(appearance)")
            toggleRefresh.tap()
            XCTAssertTrue(activity.firstMatch.waitForExistence(timeout: 5))
            rail.tap()

            XCTAssertTrue(app.navigationBars["Winter Impacts"].waitForExistence(timeout: 5))
            XCTAssertEqual(app.staticTexts["winter-classification-Overall_Impact"].label, "Winter Impacts Possible")
            let snow = app.staticTexts["winter-classification-Snow_Amount"]
            XCTAssertEqual(snow.label, "Major")
            let selectedPeriod = app.buttons["winter-outlook-day-2"]
            XCTAssertTrue(selectedPeriod.isSelected)
            app.buttons["Accept updated forecast"].tap()
            let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Minor"), object: snow)
            XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
            XCTAssertTrue(selectedPeriod.isSelected)
            XCTAssertEqual(app.staticTexts["winter-classification-Overall_Impact"].label, "Winter Impacts Possible")
            XCTAssertTrue(app.staticTexts[
                "Overall indicates No Impact for this window. Individual component forecasts indicate possible impacts."
            ].exists)
            attachScreenshot(app, named: "winter-impacts-component-conflict-\(appearance)")
            app.navigationBars["Winter Impacts"].buttons.firstMatch.tap()
            scrollToWinterRail(rail, in: scroll)
            XCTAssertTrue(rail.label.contains("Overall indicates No Impact"))
            XCTAssertTrue(rail.label.contains("Snow accumulation (Minor)"))
            attachScreenshot(app, named: "winter-impacts-rail-conflict-\(appearance)")
            rail.tap()
            XCTAssertTrue(app.navigationBars["Winter Impacts"].waitForExistence(timeout: 5))
            app.buttons["Move outside forecast"].tap()
            let unavailable = app.staticTexts["winter-outlook-unavailable"]
            XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
            XCTAssertEqual(unavailable.label, "Unavailable for this location")
            XCTAssertFalse(app.buttons["winter-outlook-day-2"].exists)
            XCTAssertFalse(snow.exists)
            app.navigationBars["Winter Impacts"].buttons.firstMatch.tap()
            XCTAssertTrue(hero.waitForExistence(timeout: 5))
            XCTAssertFalse(rail.exists)
            XCTAssertFalse(activity.firstMatch.exists)
            attachScreenshot(app, named: "winter-impacts-rail-hidden-\(appearance)")
            app.terminate()

            verifyWinterImpactsHero(appearance: appearance, day: appearance == "light" ? 1 : 2)
        }
        verifyWinterImpactsHero(appearance: "dark", day: 2, accessibilityText: true)
    }

    @MainActor
    private func verifyWinterImpactsHero(appearance: String, day: Int, accessibilityText: Bool = false) {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_DETAIL"] = "1"
        app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_RAIL"] = "1"
        app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = appearance
        app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_HERO_DAY"] = String(day)
        let initialClassification = day == 1 ? "Moderate Impacts" : "No Impact"
        if accessibilityText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()

        let hero = app.buttons["summary-primary-awareness"]
        XCTAssertTrue(hero.waitForExistence(timeout: 10))
        XCTAssertEqual(hero.label, "Severe Thunderstorm Warning")
        let scroll = app.scrollViews["summary-scroll"]
        let rail = app.buttons["summary-winter-impacts-rail"]
        XCTAssertTrue(rail.waitForExistence(timeout: 5))
        if !accessibilityText {
            scrollToWinterRail(rail, in: scroll)
            XCTAssertTrue(rail.label.contains(day == 1 ? "Moderate Impacts" : "Major Impacts"))
            attachScreenshot(app, named: "winter-impacts-official-rail-day\(day)-\(appearance)")
            scroll.swipeDown()
        }
        app.buttons["Remove highest alert"].tap()
        XCTAssertEqual(hero.label, "Tornado Watch")
        app.buttons["Remove highest alert"].tap()
        let severity = day == 1 ? "Moderate" : "Major"
        XCTAssertEqual(hero.label, "\(severity) Winter Impacts")
        let heroValue = hero.value as? String ?? ""
        XCTAssertTrue(heroValue.contains(day == 1 ? "travel may be hazardous" : "dangerous travel"))
        let primaryTiming = heroValue.components(separatedBy: ". ").first ?? ""
        XCTAssertTrue(primaryTiming.localizedCaseInsensitiveContains("today")
                      || primaryTiming.localizedCaseInsensitiveContains("tomorrow"))
        XCTAssertFalse(heroValue.contains("Day \(day)"))

        XCTAssertFalse(rail.label.contains("Day \(day)"))
        XCTAssertTrue(rail.label.contains("Snow accumulation"))
        XCTAssertEqual(rail.label.contains("Snow accumulation (Major)"), day == 1)
        let railSections = rail.label.components(separatedBy: "Higher impact:")
        let primaryRailLabel = railSections[0]
        XCTAssertTrue(primaryRailLabel.contains("\(severity) Impacts"))
        XCTAssertTrue(primaryRailLabel.contains(primaryTiming))
        XCTAssertEqual(railSections.count, day == 1 ? 2 : 1)
        XCTAssertEqual(rail.label.contains("Higher impact: Extreme Impacts"), day == 1)
        XCTAssertFalse(rail.label.contains("Minor"))
        XCTAssertFalse(rail.label.contains("Winter Impacts Possible"))
        scrollUntilHittable(hero, in: scroll)
        let screenshotVariant = accessibilityText ? "\(appearance)-ax-xxxl" : appearance
        attachScreenshot(app, named: "winter-impacts-hero-day\(day)-\(screenshotVariant)")
        scrollToWinterRail(rail, in: scroll)
        XCTAssertTrue(rail.isHittable)
        if accessibilityText {
            captureScrollableWinterRail(rail, in: scroll, app: app, name: "winter-impacts-rail-\(screenshotVariant)")
            scrollToWinterRail(rail, in: scroll)
            rail.tap()
            XCTAssertTrue(app.navigationBars["Winter Impacts"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["winter-outlook-day-1"].isSelected)
            XCTAssertEqual(app.staticTexts["winter-classification-Overall_Impact"].label, initialClassification)
            app.terminate()
            return
        }
        attachScreenshot(app, named: "winter-impacts-hero-aligned-rail-day\(day)-\(screenshotVariant)")
        if !hero.isHittable { scroll.swipeDown() }
        hero.tap()

        XCTAssertTrue(app.navigationBars["Winter Impacts"].waitForExistence(timeout: 5))
        let detail = app.navigationBars["Winter Impacts"]
        XCTAssertTrue(app.buttons["winter-outlook-day-1"].isSelected)
        XCTAssertEqual(app.staticTexts["winter-classification-Overall_Impact"].label, initialClassification)
        app.buttons["Toggle regional context"].tap()
        detail.buttons.firstMatch.tap()
        XCTAssertFalse(hero.exists)
        scrollToWinterRail(rail, in: scroll)
        XCTAssertTrue(rail.isHittable)
        rail.tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["winter-classification-Overall_Impact"].label, initialClassification)
        app.buttons["Toggle regional context"].tap()
        detail.buttons.firstMatch.tap()
        app.buttons["Accept updated forecast"].tap()
        let heroElement = app.descendants(matching: .any).matching(identifier: "summary-primary-awareness").firstMatch
        XCTAssertEqual(heroElement.label, "No Immediate Severe Threats")
        XCTAssertEqual(heroElement.value as? String, "Winter weather is still possible. See the local forecast below.")
        XCTAssertFalse(hero.exists)
        app.buttons["Accept updated forecast"].tap()
        XCTAssertEqual(heroElement.label, "Risk Data Unavailable")
        scrollToWinterRail(rail, in: scroll)
        XCTAssertTrue(rail.isHittable)
        rail.tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        app.buttons["Move outside forecast"].tap()
        let unavailable = app.staticTexts["winter-outlook-unavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertEqual(unavailable.label, "Unavailable for this location")
        detail.buttons.firstMatch.tap()
        XCTAssertEqual(heroElement.label, "Risk Data Unavailable")
        XCTAssertFalse(rail.exists)
        app.terminate()
    }

    @MainActor
    private func captureScrollableWinterRail(
        _ rail: XCUIElement, in scroll: XCUIElement, app: XCUIApplication, name: String
    ) {
        let viewport = scroll.frame.insetBy(dx: 0, dy: 8)
        let lower = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        let upper = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        for _ in 0..<8 where rail.frame.minY < viewport.minY {
            upper.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let firstFrame = rail.frame
        XCTAssertTrue((viewport.minY..<viewport.maxY).contains(firstFrame.minY), "Expected to reach the top of the rail.")

        var coveredHeight: CGFloat = 0
        for index in 1...8 {
            let frame = rail.frame
            let visible = viewport.intersection(frame)
            guard !visible.isNull, visible.height > 0 else {
                XCTFail("Expected part of the rail to be visible in capture \(index).")
                return
            }
            XCTAssertLessThanOrEqual(visible.minY - frame.minY, coveredHeight, "Rail captures must overlap.")
            coveredHeight = max(coveredHeight, visible.maxY - frame.minY)
            attachScreenshot(app, named: "\(name)-\(index)")
            if coveredHeight >= frame.height { return }
            lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTFail("Expected to reach the bottom of the rail after scrolling.")
    }

    @MainActor
    private func scrollToWinterRail(_ rail: XCUIElement, in scroll: XCUIElement) {
        let lower = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let upper = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        // Short drags keep the rail within reach at the largest accessibility text size.
        for _ in 0..<12 {
            if rail.exists && rail.isHittable { return }
            let isAboveViewport = rail.exists && rail.frame.midY < scroll.frame.minY
            let start = isAboveViewport ? upper : lower
            let end = isAboveViewport ? lower : upper
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
        }
        XCTAssertTrue(rail.isHittable, "Expected the Winter Impacts rail to be reachable.")
    }

    @MainActor
    private func verifyWinterImpactsDetail(appearance: String) {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_DETAIL"] = "1"
        app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = appearance
        let offline = appearance == "dark"
        if offline {
            app.launchEnvironment["UI_TESTS_WINTER_IMPACTS_OFFLINE"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()

        let entry = app.buttons["Open Winter Impacts"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        XCTAssertTrue(app.navigationBars["Winter Impacts"].exists)

        let scroll = app.scrollViews["winter-detail-scroll"]
        let day1 = app.buttons["winter-outlook-day-1"]
        let day2 = app.buttons["winter-outlook-day-2"]
        let day3 = app.buttons["winter-outlook-day-3"]
        let overall = app.staticTexts["winter-classification-Overall_Impact"]
        let snow = app.staticTexts["winter-classification-Snow_Amount"]
        XCTAssertTrue(day1.isSelected)
        XCTAssertEqual(overall.label, "Moderate Impacts")
        if !day2.isHittable { scrollUntilHittable(day2, in: scroll) }
        day2.tap()
        XCTAssertEqual(overall.label, "Winter Impacts Possible")
        XCTAssertTrue(app.staticTexts["Individual winter hazards are forecast. Overall forecast applicability is uncertain at this location."].exists)
        let notice = app.staticTexts[
            offline
                ? "Offline. Showing saved forecast information."
                : "A forecast update is unavailable. Showing saved information."
        ]
        XCTAssertTrue(notice.exists)
        XCTAssertEqual(snow.label, "Major")
        XCTAssertEqual(app.staticTexts["winter-classification-Snow_Load"].label, "No Impact")
        XCTAssertTrue(app.staticTexts["Ice accumulation"].exists)
        XCTAssertTrue(app.staticTexts["Blowing snow"].exists)
        let heroValidity = app.staticTexts["winter-hero-validity"]
        XCTAssertTrue(heroValidity.label.hasPrefix("Snow accumulation · "))
        let retainedOverallValidity = app.staticTexts["winter-overall-validity"]
        XCTAssertTrue(retainedOverallValidity.exists)
        let snowLoadWindow = app.staticTexts["winter-component-window-Snow_Load"]
        XCTAssertTrue(snowLoadWindow.exists)
        XCTAssertEqual(snowLoadWindow.label, "Component window · \(retainedOverallValidity.label)")
        XCTAssertFalse(app.staticTexts["winter-component-window-Snow_Amount"].exists)
        attachScreenshot(app, named: "winter-impacts-detail-hero-\(appearance)")

        scrollUntilHittable(day2, in: scroll)
        XCTAssertTrue(day2.isHittable)
        XCTAssertTrue(day2.isSelected)
        attachScreenshot(app, named: "winter-impacts-detail-outlook-\(appearance)")

        if !day1.isHittable { scroll.swipeDown() }
        XCTAssertTrue(day1.isHittable)
        day1.tap()
        XCTAssertTrue(day1.isSelected)
        XCTAssertEqual(overall.label, "Moderate Impacts")
        XCTAssertTrue(app.staticTexts["Daily routines may be disrupted, and travel may be hazardous."].exists)
        XCTAssertEqual(app.staticTexts["winter-classification-Snow_Load"].label, "Winter Weather Area")
        XCTAssertEqual(snow.label, "Forecast unavailable")
        XCTAssertTrue(app.staticTexts["Higher impact than Overall for this period."].exists)
        let differentWindow = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Component window · ")
        ).firstMatch
        XCTAssertTrue(differentWindow.exists)
        attachScreenshot(app, named: "winter-impacts-detail-matched-\(appearance)")

        let placeholder = app.descendants(matching: .any)["winter-outlook-unavailable-3"]
        XCTAssertTrue(placeholder.exists)
        XCTAssertFalse(day3.exists)
        XCTAssertTrue(day1.isSelected)

        let snowName = app.staticTexts["Snow accumulation"]
        scrollUntilHittable(snowName, in: scroll, timeout: offline ? 45 : 8)
        XCTAssertTrue(snowName.isHittable)
        attachScreenshot(app, named: "winter-impacts-detail-breakdown-\(appearance)")

        let sourceDetails = app.buttons["Source details"]
        scrollUntilHittable(sourceDetails, in: scroll, timeout: offline ? 45 : 8)
        XCTAssertTrue(sourceDetails.isHittable)
        XCTAssertTrue(app.staticTexts["winter-overall-validity"].exists)
        let sourceDay = app.staticTexts["winter-source-day"]
        XCTAssertFalse(sourceDay.exists)
        attachScreenshot(app, named: "winter-impacts-detail-forecast-\(appearance)")
        sourceDetails.tap()
        XCTAssertTrue(sourceDay.waitForExistence(timeout: 3))
        scrollUntilHittable(sourceDay, in: scroll)
        XCTAssertEqual(sourceDay.label, "WSSI · Day 1")
        let issuance = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Issued ")).firstMatch
        XCTAssertTrue(issuance.exists)
        XCTAssertTrue(issuance.label.hasSuffix("GMT"), "Issuance should use the assessed location's time zone.")
        attachScreenshot(app, named: "winter-impacts-detail-source-\(appearance)")
        XCTAssertFalse(app.buttons["View on Map"].exists)

        if !offline {
            for _ in 0..<6 where !day2.isHittable { scroll.swipeDown() }
            XCTAssertTrue(day2.isHittable)
            day2.tap()
            XCTAssertTrue(day2.isSelected)
            if !sourceDay.exists {
                scrollUntilHittable(sourceDetails, in: scroll)
                sourceDetails.tap()
            }
            XCTAssertTrue(sourceDay.waitForExistence(timeout: 3))
            XCTAssertEqual(sourceDay.label, "WSSI · Day 2")
            let sourceScope = app.staticTexts["The published forecast indicates no local impact for this window."]
            scrollUntilHittable(sourceScope, in: scroll)
            XCTAssertTrue(sourceScope.isHittable)
            attachScreenshot(app, named: "winter-impacts-no-impact-source-light")
        }
        app.terminate()
    }

    @MainActor
    func testOutlookDiscussionMapRoundTripRendersLatestDiscussionForEachDay() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let outlooksTab = app.tabBars.buttons["Outlooks"]
        XCTAssertTrue(outlooksTab.waitForExistence(timeout: 10))
        outlooksTab.tap()

        let summarySnippets = [
            "Isolated severe thunderstorms are possible through the day",
            "Isolated severe storms are possible across parts of the northern Plains",
            "Scattered thunderstorms are expected across the central Plains"
        ]
        let fullTextSnippets = [
            "far southwest WA coast",
            "Day 2 Convective Outlook. Isolated severe storms are possible",
            "Day 3 Convective Outlook. Scattered thunderstorms are expected"
        ]

        for day in 1...3 {
            let dayPicker = app.buttons["outlook-day-picker"]
            XCTAssertTrue(dayPicker.waitForExistence(timeout: 10))
            dayPicker.tap()
            app.buttons["Day \(day)"].tap()

            let latestRow = app.descendants(matching: .any).matching(identifier: "outlook-latest-row").firstMatch
            XCTAssertTrue(latestRow.waitForExistence(timeout: 10), "Expected accepted Day \(day) discussion row.")
            latestRow.tap()

            XCTAssertTrue(app.navigationBars["Day \(day) Outlook"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Day \(day) Convective Outlook"].exists)
            XCTAssertTrue(app.staticTexts["Summary"].exists)
            XCTAssertTrue(app.staticTexts["Full Discussion"].exists)
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", summarySnippets[day - 1])).firstMatch.exists)
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fullTextSnippets[day - 1])).firstMatch.exists)

            app.buttons["View Day \(day) on Map"].tap()
            let mapDiscussion = app.buttons["View Day \(day) Discussion"]
            XCTAssertTrue(mapDiscussion.waitForExistence(timeout: 10))
            mapDiscussion.tap()

            XCTAssertTrue(app.navigationBars["Day \(day) Outlook"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Day \(day) Convective Outlook"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Summary"].exists)
            XCTAssertTrue(app.staticTexts["Full Discussion"].exists)
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", summarySnippets[day - 1])).firstMatch.exists)
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fullTextSnippets[day - 1])).firstMatch.exists)
            app.navigationBars.buttons.element(boundBy: 0).tap()

            let returnedDayPicker = app.buttons["outlook-day-picker"]
            XCTAssertTrue(returnedDayPicker.waitForExistence(timeout: 10))
            XCTAssertTrue(returnedDayPicker.label.contains("Day \(day)"))
            XCTAssertTrue(app.buttons["outlook-latest-row"].exists)
        }

        app.tabBars.buttons["Map"].tap()
        outlooksTab.tap()
        let dayPicker = app.buttons["outlook-day-picker"]
        XCTAssertTrue(dayPicker.waitForExistence(timeout: 10))
        XCTAssertTrue(dayPicker.label.contains("Day 1"), "Ordinary Outlooks entry should reset the forecast day to Day 1.")
    }

    @MainActor
    func testNoCacheResolvingFixturePresentsOutsideSummaryInLightAndDarkAppearance() throws {
        let lightApp = launchNoCacheResolvingFixtureApp(colorScheme: "light", accessibilityTextSize: true)
        assertNoCacheResolvingPresentation(in: lightApp, appearance: "light")
        lightApp.terminate()

        let darkApp = launchNoCacheResolvingFixtureApp(colorScheme: "dark")
        assertNoCacheResolvingPresentation(in: darkApp, appearance: "dark")
    }

    @MainActor
    func testMapLayerPickerCyclesThroughEveryLayerAndIgnoresDuplicateSelection() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let mapTab = app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 10), "Expected Map tab to exist.")
        mapTab.tap()

        let mapLayersButton = app.buttons["Map layers"]
        XCTAssertTrue(mapLayersButton.waitForExistence(timeout: 10), "Expected map layer picker button.")

        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Wind", expectedValue: "Wind")
        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Wind", expectedValue: "Wind")
        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Hail", expectedValue: "Hail")
        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Tornado", expectedValue: "Tornado")
        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Mesoscale", expectedValue: "Mesoscale")
        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Fire", expectedValue: "Fire")
        assertLayerSelection(app, pickerButton: mapLayersButton, layerLabel: "Severe Risk", expectedValue: "Severe Risk")
    }

    @MainActor
    func testMapLayerMenuKeepsWarningToggleReachableAndFunctional() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let mapTab = app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 10), "Expected Map tab to exist.")
        mapTab.tap()

        let mapLayersButton = app.buttons["Map layers"]
        XCTAssertTrue(mapLayersButton.waitForExistence(timeout: 10), "Expected map layer menu trigger.")
        mapLayersButton.tap()

        XCTAssertFalse(app.buttons["Close"].waitForExistence(timeout: 2), "Expected the map layer chooser to open as a menu, not a sheet.")

        let warningToggle = warningOverlayToggle(in: app)
        XCTAssertTrue(warningToggle.waitForExistence(timeout: 10), "Expected the warning overlay toggle to remain reachable.")
        let initialValue = warningToggle.isSelected
        warningToggle.tap()

        // Tapping a SwiftUI Toggle in a Menu dismisses the menu on iOS. Reopen it before
        // reading the updated accessibility value and toggling back to the original state.
        mapLayersButton.tap()
        let updatedWarningToggle = warningOverlayToggle(in: app)
        XCTAssertTrue(updatedWarningToggle.waitForExistence(timeout: 10), "Expected the warning overlay toggle to remain available after changing it.")
        XCTAssertNotEqual(updatedWarningToggle.isSelected, initialValue, "Expected the warning overlay toggle to change state.")
        updatedWarningToggle.tap()
    }

    @MainActor
    func testMapLayerMenuRemainsReachableAtAccessibilityTextSizes() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let mapTab = app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 10), "Expected Map tab to exist.")
        mapTab.tap()

        let mapLayersButton = app.buttons["Map layers"]
        XCTAssertTrue(mapLayersButton.waitForExistence(timeout: 10), "Expected the map layer menu trigger at accessibility text sizes.")
        mapLayersButton.tap()

        XCTAssertFalse(app.buttons["Close"].waitForExistence(timeout: 2), "Expected the accessibility-size chooser to stay a menu, not a sheet.")
        XCTAssertTrue(warningOverlayToggle(in: app).waitForExistence(timeout: 10), "Expected the warning overlay toggle to remain reachable at accessibility text sizes.")
    }

    @MainActor
    func testMapAwarenessSummaryCompactsAndCoordinatesWithLegendAtAccessibilityTextSize() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let mapTab = app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 10), "Expected Map tab to exist.")
        mapTab.tap()

        let awareness = app.buttons["map-awareness-summary-compact"]
        let layerMenu = app.buttons["Map layers"]
        XCTAssertTrue(awareness.waitForExistence(timeout: 10), "Expected the oversized active warning to use its compact presentation.")
        XCTAssertTrue(awareness.label.localizedCaseInsensitiveContains("warning"), "Expected the compact control to identify the active warning.")
        XCTAssertTrue(layerMenu.waitForExistence(timeout: 10), "Expected the map layer menu to remain available.")
        XCTAssertFalse(awareness.frame.intersects(layerMenu.frame), "Expected awareness content and map controls to remain separate.")

        awareness.tap()
        XCTAssertTrue(app.navigationBars["Awareness Summary"].waitForExistence(timeout: 10), "Expected the full awareness summary to expand in its sheet.")
        let expandedAwareness = app.staticTexts["map-awareness-summary"]
        XCTAssertTrue(expandedAwareness.waitForExistence(timeout: 10), "Expected the full warning content in the expanded presentation.")
        XCTAssertTrue(
            (expandedAwareness.value as? String)?.contains("Until") == true,
            "Expected the active warning expiration to remain available to VoiceOver."
        )
        app.buttons["Close"].tap()
        XCTAssertTrue(awareness.waitForExistence(timeout: 10), "Closing the expanded warning should retain its compact map control.")

        let legendButton = app.buttons["Map legend"]
        XCTAssertTrue(legendButton.waitForExistence(timeout: 10), "Expected the legend control to remain available beside the compact warning.")
        legendButton.tap()
        XCTAssertTrue(app.navigationBars["Legend"].waitForExistence(timeout: 10), "Expected the legend to expand in its existing sheet.")
        app.buttons["Close"].tap()

        XCTAssertTrue(awareness.waitForExistence(timeout: 10), "Opening and closing the legend should leave the warning visible in its compact presentation.")
    }

    @MainActor
    func testMapLegendCompactTriggerOpensSheetWithNativeCancellationAction() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let mapTab = app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 10), "Expected Map tab to exist.")
        mapTab.tap()

        let mapLayersButton = app.buttons["Map layers"]
        XCTAssertTrue(mapLayersButton.waitForExistence(timeout: 10), "Expected the map layer menu trigger.")
        XCTAssertGreaterThanOrEqual(mapLayersButton.frame.size.width, 44)
        XCTAssertGreaterThanOrEqual(mapLayersButton.frame.size.height, 44)

        mapLayersButton.tap()
        let warningToggle = warningOverlayToggle(in: app)
        XCTAssertTrue(warningToggle.waitForExistence(timeout: 10), "Expected the warning overlay toggle to remain reachable.")
        XCTAssertGreaterThanOrEqual(warningToggle.frame.size.width, 44)
        XCTAssertGreaterThanOrEqual(warningToggle.frame.size.height, 44)

        mapLayersButton.tap()

        let mapLegendButton = app.buttons["Map legend"]
        XCTAssertTrue(mapLegendButton.waitForExistence(timeout: 10), "Expected the compact map legend trigger at accessibility text sizes.")
        XCTAssertGreaterThanOrEqual(mapLegendButton.frame.size.width, 44)
        XCTAssertGreaterThanOrEqual(mapLegendButton.frame.size.height, 44)

        mapLegendButton.tap()

        let closeButton = app.buttons["Close"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 10), "Expected the legend sheet to expose a native cancellation action.")
        XCTAssertGreaterThanOrEqual(closeButton.frame.size.width, 44)
        XCTAssertTrue(closeButton.isEnabled, "Expected the native cancellation action to be available.")

        let screenshotURL = URL(fileURLWithPath: "/private/tmp/AN26-map-legend.png")
        do {
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: screenshotURL)
        } catch {
            XCTFail("Expected to write a representative map screenshot: \(error)")
        }

        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "AN-26 map legend"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertTrue(app.navigationBars["Legend"].waitForExistence(timeout: 10), "Expected the legend sheet title to remain intact.")
    }

    @MainActor
    func testOutlookDetailOpensFromTheLatestOutlookRow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let outlooksTab = app.tabBars.buttons["Outlooks"]
        XCTAssertTrue(outlooksTab.waitForExistence(timeout: 10), "Expected Outlooks tab to exist.")
        outlooksTab.tap()

        let latestOutlookRow = app.descendants(matching: .any)["outlook-latest-row"]
        XCTAssertTrue(latestOutlookRow.waitForExistence(timeout: 10), "Expected the latest outlook row to appear.")
        XCTAssertGreaterThanOrEqual(latestOutlookRow.frame.size.height, 44)
        latestOutlookRow.tap()

        XCTAssertTrue(app.navigationBars["Day 1 Outlook"].waitForExistence(timeout: 10), "Expected the detail view to open.")
        saveScreenshot(app, named: "outlook-detail-light")
    }

    @MainActor
    func testIntegratedTodayAndMapAccessibilityInBothAppearances() throws {
        for appearance in ["light", "dark"] {
            let app = launchStormSetupFixtureApp(colorScheme: appearance, accessibilityTextSize: true)
            let summary = app.scrollViews["summary-scroll"]
            XCTAssertTrue(summary.waitForExistence(timeout: 10))
            let warning = app.buttons["summary-primary-awareness"]
            XCTAssertTrue(warning.waitForExistence(timeout: 10))
            XCTAssertEqual(warning.label, "Severe Thunderstorm Warning")
            XCTAssertTrue((warning.value as? String ?? "").contains("Seek shelter immediately"))
            attachScreenshot(app, named: "integrated-today-ax5-\(appearance)")

            let alerts = app.buttons["Alert Center"]
            scrollUntilHittable(alerts, in: summary, timeout: 30)
            XCTAssertTrue(alerts.isHittable)
            let alertsHeading = app.staticTexts["Local Alerts"]
            XCTAssertGreaterThanOrEqual(alerts.frame.minY, alertsHeading.frame.maxY)
            attachScreenshot(app, named: "integrated-local-alerts-ax5-\(appearance)")
            let localWarning = app.buttons["local-alert-row-ui-test-warning-001"]
            scrollUntilHittable(localWarning, in: summary, timeout: 30)
            XCTAssertTrue(localWarning.label.contains("Wind gusts up to 70 mph"))
            XCTAssertTrue(localWarning.label.contains("Hail up to 2.00 in"))
            attachScreenshot(app, named: "integrated-alert-row-ax5-\(appearance)")

            app.tabBars.buttons["Map"].tap()
            let legend = app.buttons["Map legend"]
            XCTAssertTrue(legend.waitForExistence(timeout: 10))
            XCTAssertTrue(legend.isHittable)
            let awareness = app.buttons["map-awareness-summary-compact"]
            if awareness.exists {
                XCTAssertLessThanOrEqual(awareness.frame.maxY, legend.frame.minY)
            }
            attachScreenshot(app, named: "integrated-map-ax5-\(appearance)")
            legend.tap()
            XCTAssertTrue(app.navigationBars["Legend"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Close"].isHittable)
            attachScreenshot(app, named: "integrated-map-legend-ax5-\(appearance)")
            app.terminate()
        }
    }

    @MainActor
    func testTodayOutlookSummaryOpensDetail() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let todayTab = app.tabBars.buttons["Today"]
        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected Today tab to exist.")
        todayTab.tap()

        let summaryScrollView = app.scrollViews["summary-scroll"]
        XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected Today summary to load.")

        let allOutlooksButton = app.buttons["summary-all-outlooks-button"]
        scrollUntilHittable(allOutlooksButton, in: summaryScrollView)
        XCTAssertTrue(allOutlooksButton.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(allOutlooksButton.frame.size.height, 44)

        let outlookCard = app.buttons["summary-outlook-card"]
        scrollUntilHittable(outlookCard, in: summaryScrollView)
        XCTAssertTrue(outlookCard.waitForExistence(timeout: 10), "Expected the Outlook summary to appear.")
        XCTAssertGreaterThanOrEqual(outlookCard.frame.size.height, 44)
        attachScreenshot(app, named: "today-outlook-summary")
        outlookCard.tap()

        XCTAssertTrue(app.navigationBars["Day 1 Outlook"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testOutlookDetailOpensFromTheLatestOutlookRowAtAccessibilityTextSize() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let outlooksTab = app.tabBars.buttons["Outlooks"]
        XCTAssertTrue(outlooksTab.waitForExistence(timeout: 10), "Expected Outlooks tab to exist.")
        outlooksTab.tap()

        let latestOutlookRow = app.descendants(matching: .any)["outlook-latest-row"]
        let outlookList = app.collectionViews.firstMatch
        XCTAssertTrue(outlookList.waitForExistence(timeout: 10), "Expected the Outlook list at accessibility sizes.")
        scrollUntilHittable(latestOutlookRow, in: outlookList, timeout: 20)
        XCTAssertTrue(latestOutlookRow.exists, "Expected the latest outlook row to appear at accessibility sizes.")
        XCTAssertGreaterThanOrEqual(latestOutlookRow.frame.size.height, 44)
        latestOutlookRow.tap()

        XCTAssertTrue(app.navigationBars["Day 1 Outlook"].waitForExistence(timeout: 10), "Expected the detail view to open at accessibility sizes.")
        saveScreenshot(app, named: "outlook-detail-ax")
    }

    @MainActor
    func testSettingsShowsNotificationRecoveryCopyWhenAuthorizationDenied() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_NOTIFICATION_AUTH_MODE"] = "denied"
        app.launch()

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Expected Settings tab to exist.")
        settingsTab.tap()

        let notificationRecoveryCopy = app.staticTexts.matching(
            NSPredicate(
                format: "label == %@",
                "Notifications are disabled for SkyAware in iOS Settings. Your preferences are preserved and will apply again if you re-enable notifications."
            )
        ).firstMatch
        XCTAssertTrue(
            notificationRecoveryCopy.waitForExistence(timeout: 10),
            "Expected blocked notification copy to appear when authorization is denied."
        )

        XCTAssertTrue(app.switches["Mesoscale Discussion Alerts"].waitForExistence(timeout: 10), "Expected mesoscale discussion copy to use canonical terminology.")
        XCTAssertTrue(app.switches["Local Severe-Weather Alerts"].waitForExistence(timeout: 10), "Expected local severe-weather alert copy to use canonical terminology.")
        XCTAssertTrue(app.switches["Share Approximate Location for Alerts"].waitForExistence(timeout: 10), "Expected location-sharing copy to use canonical terminology.")
        XCTAssertTrue(
            app.staticTexts["Get local severe-weather alerts relevant to your area."].waitForExistence(timeout: 10),
            "Expected local severe-weather helper copy to appear."
        )
        XCTAssertTrue(
            app.staticTexts["Share an approximate location so SkyAware can match alerts to your area."].waitForExistence(timeout: 10),
            "Expected location-sharing helper copy to appear."
        )

        let openSettingsButton = app.buttons["Open Settings"]
        XCTAssertTrue(openSettingsButton.waitForExistence(timeout: 10), "Expected Open Settings action to appear when authorization is denied.")
        openSettingsButton.tap()

        let settingsApp = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(settingsApp.waitForExistence(timeout: 10), "Expected Open Settings to switch to the Settings app.")
    }

    @MainActor
    func testSettingsShowsNotificationAvailabilityCopyWhenAuthorizationAuthorized() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_NOTIFICATION_AUTH_MODE"] = "authorized"
        app.launch()

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Expected Settings tab to exist.")
        settingsTab.tap()

        XCTAssertTrue(
            app.staticTexts["iOS can deliver SkyAware notifications normally."].waitForExistence(timeout: 10),
            "Expected authorized notification copy to appear when authorization is granted."
        )
        XCTAssertFalse(app.buttons["Open Settings"].exists, "Did not expect Open Settings when authorization is available.")
    }

    @MainActor
    func testSettingsShowsNotificationPendingCopyWhenAuthorizationNotDetermined() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_NOTIFICATION_AUTH_MODE"] = "notDetermined"
        app.launch()

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Expected Settings tab to exist.")
        settingsTab.tap()

        XCTAssertTrue(
            app.staticTexts["SkyAware can ask iOS for notification access. Your preferences are saved now and will apply if you allow notifications."].waitForExistence(timeout: 10),
            "Expected pending notification copy to appear when authorization is not determined."
        )
        XCTAssertFalse(app.buttons["Open Settings"].exists, "Did not expect Open Settings while authorization is not determined.")
    }

    @MainActor
    func testFirstLaunchOnboardingCompletesSuccessfully() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = "light"
        app.launchEnvironment["UI_TESTS_RESET_ONBOARDING"] = "1"
        app.launch()

        let getStartedButton = app.buttons["Get Started"]
        XCTAssertTrue(getStartedButton.waitForExistence(timeout: 10), "Expected onboarding welcome screen on first launch.")
        getStartedButton.tap()

        let understandButton = app.buttons["I Understand"]
        XCTAssertTrue(understandButton.waitForExistence(timeout: 10), "Expected onboarding disclaimer screen.")
        understandButton.tap()

        let locationSkipButton = app.buttons["Skip for Now"]
        XCTAssertTrue(locationSkipButton.waitForExistence(timeout: 10), "Expected location permission onboarding step.")
        locationSkipButton.tap()

        let notificationSkipButton = app.buttons["Skip for Now"]
        XCTAssertTrue(notificationSkipButton.waitForExistence(timeout: 10), "Expected notification permission onboarding step.")
        notificationSkipButton.tap()

        XCTAssertTrue(app.buttons["Enable Winter Impacts"].waitForExistence(timeout: 10))
        let progress = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Optional Winter Impacts step. Required setup is complete.")
        ).firstMatch
        XCTAssertTrue(progress.exists)
        attachScreenshot(app, named: "winter-impacts-light")
        app.buttons["onboarding-winter-impacts-not-now"].tap()

        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected app home tabs after onboarding completion.")
        app.tabBars.buttons["Settings"].tap()
        let toggle = app.switches["settings-winter-impacts-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.value as? String, "0")
    }

    @MainActor
    func testLaunchPresentsDisclaimerBeforeDeniedLocationRecoveryWhenBothApply() throws {
        let app = XCUIApplication()
        configureLaunchDefaults(onboardingComplete: true, disclaimerAcceptedVersion: 0, for: app)
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "restricted"
        app.launch()

        let disclaimerButton = app.buttons["I Understand"]
        XCTAssertTrue(disclaimerButton.waitForExistence(timeout: 10), "Expected the disclaimer sheet to appear first.")
        XCTAssertFalse(app.buttons["Open Settings"].exists, "Did not expect the location recovery sheet before the disclaimer was accepted.")

        disclaimerButton.tap()

        let locationButton = app.buttons["Open Settings"]
        XCTAssertTrue(locationButton.waitForExistence(timeout: 10), "Expected the restricted-location sheet after accepting the disclaimer.")
    }

    @MainActor
    func testLaunchPresentsDisclaimerOnlyWhenDisclaimerIsStale() throws {
        let app = XCUIApplication()
        configureLaunchDefaults(onboardingComplete: true, disclaimerAcceptedVersion: 0, for: app)
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launch()

        let disclaimerButton = app.buttons["I Understand"]
        XCTAssertTrue(disclaimerButton.waitForExistence(timeout: 10), "Expected the disclaimer sheet to appear when the stored version is stale.")
        XCTAssertFalse(app.buttons["Enable Location"].exists, "Did not expect a restricted-location sheet when location is authorized.")

        disclaimerButton.tap()
        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected home after accepting the disclaimer when no launch sheets remain.")
    }

    @MainActor
    func testLaunchPresentsDeniedLocationRecoveryOnlyWhenDisclaimerIsCurrent() throws {
        let app = XCUIApplication()
        configureLaunchDefaults(onboardingComplete: true, disclaimerAcceptedVersion: 1, for: app)
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "restricted"
        app.launch()

        let locationButton = app.buttons["Open Settings"]
        XCTAssertTrue(locationButton.waitForExistence(timeout: 10), "Expected the restricted-location sheet when the disclaimer is current.")
        XCTAssertFalse(app.buttons["I Understand"].exists, "Did not expect the disclaimer sheet when the stored version is current.")
    }

    @MainActor
    func testOnboardingWhileUsingShowsAlwaysUpgradePageAndAllowsNotNow() throws {
        resetReliabilityLedgerDefaults()
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = "dark"
        app.launchEnvironment["UI_TESTS_RESET_ONBOARDING"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        XCTAssertTrue(app.buttons["Get Started"].waitForExistence(timeout: 10), "Expected onboarding welcome screen.")
        app.buttons["Get Started"].tap()

        XCTAssertTrue(app.buttons["I Understand"].waitForExistence(timeout: 10), "Expected onboarding disclaimer screen.")
        app.buttons["I Understand"].tap()

        let enableLocationButton = app.buttons["Enable Location"]
        XCTAssertTrue(enableLocationButton.waitForExistence(timeout: 10), "Expected location permission step.")
        enableLocationButton.tap()

        let enableAlwaysButton = app.buttons["Enable Background Location"]
        XCTAssertTrue(enableAlwaysButton.waitForExistence(timeout: 10), "Expected Always upgrade onboarding page.")

        let notNowButton = app.buttons["Not Now"]
        XCTAssertTrue(notNowButton.waitForExistence(timeout: 10), "Expected Not Now action on Always upgrade page.")
        notNowButton.tap()

        let notificationSkipButton = app.buttons["Skip for Now"]
        XCTAssertTrue(notificationSkipButton.waitForExistence(timeout: 10), "Expected notification permission onboarding step.")
        notificationSkipButton.tap()

        let enableWinterImpacts = app.buttons["Enable Winter Impacts"]
        XCTAssertTrue(enableWinterImpacts.waitForExistence(timeout: 10))
        attachScreenshot(app, named: "winter-impacts-dark")
        enableWinterImpacts.tap()

        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected app home tabs after onboarding completion.")
        assertReliabilityAskCountEquals(0)

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "UI_TESTS_RESET_ONBOARDING")
        app.launchArguments = []
        app.launch()
        let settings = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let toggle = app.switches["settings-winter-impacts-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.value as? String, "1")
    }

    @MainActor
    func testOnboardingSwipeCannotBypassRequiredSteps() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_RESET_ONBOARDING"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launch()

        let getStartedButton = app.buttons["Get Started"]
        XCTAssertTrue(getStartedButton.waitForExistence(timeout: 10), "Expected onboarding welcome screen.")
        app.swipeLeft()
        XCTAssertTrue(getStartedButton.exists, "Expected the welcome page to ignore swipe navigation.")

        getStartedButton.tap()

        let understandButton = app.buttons["I Understand"]
        XCTAssertTrue(understandButton.waitForExistence(timeout: 10), "Expected onboarding disclaimer screen.")
        app.swipeLeft()
        XCTAssertTrue(understandButton.exists, "Expected the disclaimer page to ignore swipe navigation.")

        understandButton.tap()

        let enableLocationButton = app.buttons["Enable Location"]
        XCTAssertTrue(enableLocationButton.waitForExistence(timeout: 10), "Expected the location permission step.")
        app.swipeLeft()
        XCTAssertTrue(enableLocationButton.exists, "Expected the location permission page to ignore swipe navigation.")
        XCTAssertFalse(app.buttons["Allow Notifications"].exists, "Swipe should not jump straight to notifications.")
    }

    @MainActor
    func testSummaryShowsTwoLocationRequiredBlocksWhenLocationIsRestricted() throws {
        let app = launchHomeForLocationPermissionScenario(mode: "restricted")
        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected Today tab to exist.")

        let awarenessLocationMessage = app.staticTexts[
            "Enable location access to load local risk, alerts, and weather conditions."
        ]
        let localAlertsLocationMessage = app.staticTexts[
            "Active alerts appear after SkyAware resolves your local county and fire zone."
        ]

        XCTAssertTrue(
            awarenessLocationMessage.waitForExistence(timeout: 10),
            "Expected Today's awareness section to explain that location is required."
        )
        XCTAssertTrue(
            localAlertsLocationMessage.waitForExistence(timeout: 10),
            "Expected Local Alerts to explain that location is required."
        )
    }

    @MainActor
    func testSummaryDoesNotShowLocationRequiredBlocksWhenLocationIsAuthorized() throws {
        let app = launchHomeForLocationPermissionScenario(mode: "authorized")
        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected Today tab to exist.")

        let locationRequiredLabels = app.staticTexts.matching(NSPredicate(format: "label == %@", "Location Required"))
        XCTAssertEqual(
            locationRequiredLabels.count,
            0,
            "Did not expect 'Location Required' blocks when location permission is authorized."
        )
    }

    @MainActor
    func testSummaryAlertTapShowsSheetAndAlertTabTapShowsWatchDetailView() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-winterImpactsEnabled", "NO"]
        app.launch()

        let todayTab = app.tabBars.buttons["Today"]
        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected Today tab to exist.")

        let hero = app.buttons["summary-primary-awareness"]
        XCTAssertTrue(hero.waitForExistence(timeout: 10))
        XCTAssertEqual(hero.label, "Severe Thunderstorm Warning")
        let heroValue = hero.value as? String ?? ""
        XCTAssertTrue(heroValue.contains("Until "))
        XCTAssertTrue(heroValue.contains("Seek shelter immediately"))
        hero.tap()
        XCTAssertTrue(app.buttons["alert-center-watch-row-ui-test-warning-001"].waitForExistence(timeout: 10))
        todayTab.tap()

        let summaryWatchRow = app.buttons["local-alert-row-ui-test-watch-001"]
        XCTAssertTrue(summaryWatchRow.waitForExistence(timeout: 10), "Expected seeded watch row to appear in Summary local alerts.")
        summaryWatchRow.tap()

        let summarySheetDetail = app.otherElements["summary-watch-detail-sheet"]
        XCTAssertTrue(summarySheetDetail.waitForExistence(timeout: 10), "Expected WatchDetailView sheet to appear from Summary tap.")
        XCTAssertFalse(app.navigationBars["Weather Alert"].exists, "Summary local alert should open as a sheet, not push full detail.")

        summarySheetDetail.swipeDown()
        XCTAssertTrue(
            summarySheetDetail.waitForNonExistence(timeout: 10),
            "Expected Summary watch detail sheet to dismiss before continuing."
        )
        XCTAssertTrue(summaryWatchRow.waitForExistence(timeout: 10), "Expected sheet dismissal to return to Summary.")

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()

        let alertCenterWatchRow = app.buttons["alert-center-watch-row-ui-test-watch-001"]
        XCTAssertTrue(alertCenterWatchRow.waitForExistence(timeout: 10), "Expected seeded watch to appear in Alerts tab.")
        alertCenterWatchRow.tap()

        XCTAssertTrue(app.navigationBars["Weather Alert"].waitForExistence(timeout: 10), "Expected Alert tab watch tap to push WatchDetailView.")
        saveScreenshot(app, named: "alert-detail-light")
    }

    @MainActor
    func testTodayLocalAlertsRefreshAndScrollingRemainUsableAtAccessibilityTextSize() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let summaryScrollView = app.scrollViews["summary-scroll"]
        XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected the Today scroll view at accessibility text sizes.")
        XCTAssertTrue(app.staticTexts["Current Conditions"].waitForExistence(timeout: 10))

        summaryScrollView.swipeDown()
        XCTAssertTrue(summaryScrollView.exists, "Expected pull-to-refresh interaction to preserve the Today surface.")

        let warningRow = app.buttons["local-alert-row-ui-test-warning-001"]
        scrollUntilHittable(warningRow, in: summaryScrollView, timeout: 20)
        XCTAssertTrue(warningRow.isHittable, "Expected the seeded Local Alerts warning to remain reachable by scrolling.")
        XCTAssertGreaterThanOrEqual(warningRow.frame.size.height, 44, "Expected the warning row touch target to remain at least 44 points tall.")

        XCTAssertTrue(app.tabBars.buttons["Today"].isHittable, "Expected the Today tab to remain reachable after refreshing and scrolling.")

        attachScreenshot(app, named: "today-current-alerts-ax")
    }

    @MainActor
    func testTodayAcceptedMotionPreservesReadingsAndWarningSemantics() throws {
        let motion = try simulatorReduceMotionControl()
        defer { motion.restore() }

        for reduceMotion in [false, true] {
            motion.set(reduceMotion ? "1" : "0")
            let app = XCUIApplication()
            app.launchEnvironment["UI_TESTS_TODAY_MOTION"] = "1"
            app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
            app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
            app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
            app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = reduceMotion ? "dark" : "light"
            if reduceMotion {
                app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
            }
            app.launch()
            let summary = app.scrollViews.firstMatch
            let reapply = app.buttons["Reapply readings"]
            XCTAssertTrue(reapply.waitForExistence(timeout: 10))
            XCTAssertEqual(reapply.value as? String, reduceMotion ? "Reduce Motion on" : "Reduce Motion off")
            func metric(_ label: String) -> XCUIElement {
                summary.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
            }
            let visibility = metric("Visibility")
            let humidity = metric("Humidity")
            let airQuality = metric("Air Quality")
            let warning = app.buttons["local-alert-row-ui-test-warning-001"]
            let watch = app.buttons["local-alert-row-ui-test-watch-001"]
            let warningDetails = warning.staticTexts.containing(
                NSPredicate(format: "label CONTAINS %@", "Destructive winds possible")
            ).firstMatch
            let empty = app.descendants(matching: .any)["summary-local-alerts-no-active-rail"].firstMatch

            XCTAssertEqual(visibility.value as? String, "8.0 mi, Reduced")
            let settledFrame = visibility.frame
            reapply.tap()
            XCTAssertEqual(visibility.value as? String, "8.0 mi, Reduced")
            XCTAssertEqual(visibility.frame, settledFrame)

            app.buttons["Update weather"].tap()
            XCTAssertEqual(visibility.value as? String, "10.0 mi, Good")
            XCTAssertEqual(humidity.value as? String, "71%")
            XCTAssertTrue((airQuality.value as? String)?.contains("46, good") == true)

            app.buttons["Update weather, air quality and alerts"].tap()
            XCTAssertTrue(warning.exists)
            XCTAssertFalse(empty.exists)
            XCTAssertEqual(visibility.value as? String, "7.0 mi, Reduced")
            XCTAssertEqual(humidity.value as? String, "62%")
            XCTAssertTrue((airQuality.value as? String)?.contains("121, unhealthy for sensitive groups") == true)
            XCTAssertFalse(warningDetails.exists)

            app.buttons["Add watch and warning details"].tap()
            XCTAssertTrue(watch.exists)
            XCTAssertTrue(warningDetails.exists)
            scrollUntilHittable(warning, in: summary, timeout: 10)
            XCTAssertTrue(warning.isHittable)
            attachScreenshot(app, named: reduceMotion ? "today-motion-reduced-warning" : "today-motion-warning")

            let expire = app.buttons["Expire local alerts"]
            for _ in 0..<4 where !expire.isHittable {
                summary.swipeDown()
            }
            XCTAssertTrue(expire.isHittable)
            expire.tap()
            XCTAssertFalse(warning.exists)
            XCTAssertFalse(watch.exists)
            XCTAssertTrue(empty.exists)
            XCTAssertEqual(humidity.value as? String, "62%")
            app.terminate()
        }
    }

    @MainActor
    func testStormSetupSummaryOpensDetail() throws {
        let app = launchStormSetupFixtureApp(colorScheme: nil)

        let todayTab = app.tabBars.buttons["Today"]
        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected Today tab to exist.")

        let summaryScrollView = app.scrollViews["summary-scroll"]
        XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected Summary scroll view to exist.")

        let localAlert = app.buttons["local-alert-row-ui-test-warning-001"]
        let stormSetupCard = app.buttons["summary-storm-setup-card"]
        scrollUntilHittable(localAlert, in: summaryScrollView)
        scrollUntilHittable(stormSetupCard, in: summaryScrollView)
        XCTAssertTrue(localAlert.waitForExistence(timeout: 10), "Expected seeded local alert to appear in Summary.")
        XCTAssertTrue(stormSetupCard.waitForExistence(timeout: 10), "Expected Storm Setup card to appear in Summary.")
        XCTAssertLessThan(localAlert.frame.minY, stormSetupCard.frame.minY, "Expected local alerts to appear before Storm Setup.")
        let fireRiskRow = app.buttons["Fire Risk"]
        scrollUntilHittable(fireRiskRow, in: summaryScrollView)
        XCTAssertTrue((fireRiskRow.value as? String ?? "").contains("Elevated"))

        let atmosphericConditions = app.otherElements["summary-atmospheric-conditions"]
        XCTAssertTrue(
            atmosphericConditions.exists,
            "Expected Atmospheric Conditions to remain available alongside Storm Setup."
        )
        XCTAssertTrue(stormSetupCard.label.contains("Storm Setup"))
        XCTAssertTrue((stormSetupCard.value as? String ?? "").contains("Supportive"))

        saveScreenshot(app, named: "storm-setup-summary-light")

        stormSetupCard.tap()

        let detailTitle = app.navigationBars["Storm Setup"]
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 10), "Expected Storm Setup detail to open.")

        let detailScrollView = app.scrollViews["storm-setup-detail"]
        XCTAssertTrue(detailScrollView.waitForExistence(timeout: 10), "Expected Storm Setup detail scroll view to exist.")

        let ingredientsHeading = app.staticTexts["Ingredients"]
        scrollUntilHittable(ingredientsHeading, in: detailScrollView)
        XCTAssertTrue(ingredientsHeading.exists, "Expected ingredients section to appear.")

        let fuelAndInstability = app.staticTexts["Fuel & Instability"]
        scrollUntilHittable(fuelAndInstability, in: detailScrollView)
        XCTAssertTrue(fuelAndInstability.exists, "Expected detailed ingredient groups to remain reachable.")
        XCTAssertTrue(app.otherElements["Mixed-layer CAPE. 1,825."].exists, "Expected representative detailed ingredients to appear.")

        let guidanceInfo = app.buttons["storm-setup-guidance-info"]
        XCTAssertTrue(guidanceInfo.waitForExistence(timeout: 10), "Expected the guidance info action to appear.")

        guidanceInfo.tap()

        let guidanceSheet = app.scrollViews["storm-setup-guidance-sheet"]
        XCTAssertTrue(guidanceSheet.waitForExistence(timeout: 10), "Expected the guidance sheet to appear.")
        XCTAssertTrue(app.navigationBars["About HRRR guidance"].waitForExistence(timeout: 10), "Expected the guidance sheet title to appear.")

        app.buttons["Done"].tap()

        XCTAssertTrue(guidanceSheet.waitForNonExistence(timeout: 10), "Expected the guidance sheet to dismiss.")
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 10), "Expected Storm Setup navigation to remain intact after dismissing the sheet.")

        saveScreenshot(app, named: "storm-setup-detail-light")

        app.terminate()

        let darkApp = launchStormSetupFixtureApp(colorScheme: "dark", fixture: "refreshing-supportive")
        XCTAssertTrue(darkApp.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected Today tab to exist in dark appearance.")
        XCTAssertTrue(darkApp.buttons["summary-storm-setup-card"].waitForExistence(timeout: 10), "Expected Storm Setup card to appear in dark appearance.")
        XCTAssertFalse(darkApp.staticTexts["Updating your conditions…"].exists)
        XCTAssertFalse(darkApp.staticTexts["Conditions up to date"].exists)

        let darkSummaryScrollView = darkApp.scrollViews["summary-scroll"]
        XCTAssertTrue(darkSummaryScrollView.waitForExistence(timeout: 10), "Expected Summary scroll view to exist in dark appearance.")
        let darkStormSetupCard = darkApp.buttons["summary-storm-setup-card"]
        scrollUntilHittable(darkStormSetupCard, in: darkSummaryScrollView)
        let refreshValue = NSPredicate(format: "value CONTAINS %@", "Refreshing Storm Setup")
        XCTAssertTrue(
            darkApp.buttons.matching(refreshValue).matching(identifier: "summary-storm-setup-card")
                .firstMatch.waitForExistence(timeout: 2),
            "Expected the cached Storm Setup card to expose its refresh activity."
        )
        saveScreenshot(darkApp, named: "storm-setup-summary-dark")
        darkStormSetupCard.tap()

        let darkDetailTitle = darkApp.navigationBars["Storm Setup"]
        XCTAssertTrue(darkDetailTitle.waitForExistence(timeout: 10), "Expected Storm Setup detail to open in dark appearance.")
        let darkDetailScrollView = darkApp.scrollViews["storm-setup-detail"]
        XCTAssertTrue(darkDetailScrollView.waitForExistence(timeout: 10), "Expected Storm Setup detail scroll view in dark appearance.")
        assertStormSetupDetailIncludesProfileAnalysis(in: darkApp, detailScrollView: darkDetailScrollView)
        saveScreenshot(darkApp, named: "storm-setup-detail-dark")
    }

    @MainActor
    func testStormSetupDiagnosticsForceDisplayOverridesDisabledFeature() throws {
        let app = launchStormSetupFixtureApp(
            colorScheme: nil,
            stormSetupEnabled: false,
            forceDisplay: true
        )

        let summaryScrollView = app.scrollViews["summary-scroll"]
        XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected Summary scroll view to exist.")

        let stormSetupCard = app.buttons["summary-storm-setup-card"]
        scrollUntilHittable(stormSetupCard, in: summaryScrollView)
        XCTAssertTrue(stormSetupCard.exists, "Expected forced Storm Setup card while the feature is disabled.")

        stormSetupCard.tap()

        XCTAssertTrue(
            app.navigationBars["Storm Setup"].waitForExistence(timeout: 10),
            "Expected forced Storm Setup card to open its detail."
        )
        XCTAssertFalse(
            app.otherElements["storm-setup-advanced-details"].exists,
            "Force display must not enable Detailed Ingredients while Storm Setup is disabled."
        )
    }

    @MainActor
    func testStormSetupCompactStatesExposeNoninteractiveSemantics() throws {
        let cases: [(fixture: String, title: String, detailedIngredientsEnabled: Bool, colorScheme: String?, accessibilityTextSize: Bool, reduceMotion: Bool)] = [
            ("analyzing", "Analyzing your storm setup", false, nil, false, true),
            ("weak", "No notable storm setup", false, nil, true, false),
            ("analysis-not-needed", "Analysis not needed", false, nil, false, false),
            ("unavailable", "Storm Setup unavailable", false, "dark", false, false)
        ]

        for testCase in cases {
            let app = launchStormSetupFixtureApp(
                colorScheme: testCase.colorScheme,
                accessibilityTextSize: testCase.accessibilityTextSize,
                emptyAlerts: true,
                detailedIngredientsEnabled: testCase.detailedIngredientsEnabled,
                reduceMotion: testCase.reduceMotion,
                fixture: testCase.fixture
            )
            let summaryScrollView = app.scrollViews["summary-scroll"]
            let statusCard = app.descendants(matching: .any)["summary-storm-setup-status-card"]

            XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected Summary scroll view for \(testCase.fixture).")
            summaryScrollView.swipeUp()
            XCTAssertTrue(
                statusCard.waitForExistence(timeout: 10),
                "Expected the \(testCase.fixture) Storm Setup status card."
            )
            scrollUntilHittable(statusCard, in: summaryScrollView)
            XCTAssertEqual(statusCard.label, "Storm Setup")
            XCTAssertTrue(
                String(describing: statusCard.value).contains(testCase.title),
                "Expected the status value to name \(testCase.title)."
            )
            let activityVisible = NSPredicate(format: "value CONTAINS %@", "Refreshing Storm Setup")
            if testCase.fixture == "analyzing" {
                XCTAssertTrue(
                    XCTWaiter.wait(
                        for: [XCTNSPredicateExpectation(predicate: activityVisible, object: statusCard)], timeout: 3
                    ) == .completed,
                    "Expected visible analysis activity to be included in the accessible card value."
                )
            } else {
                XCTAssertFalse(activityVisible.evaluate(with: statusCard), "Terminal status must not expose activity.")
            }
            XCTAssertFalse(app.buttons["summary-storm-setup-card"].exists, "Status cards must not expose a navigation control.")

            statusCard.tap()
            XCTAssertFalse(app.navigationBars["Storm Setup"].exists, "Status cards must not navigate to Storm Setup detail.")
            app.terminate()
        }
    }

    @MainActor
    func testStormSetupActivityTransitionsToResolvedGuidance() throws {
        let motion = try simulatorReduceMotionControl()
        defer { motion.restore() }

        for appearance in ["light", "dark"] {
            let reduceMotion = appearance == "dark"
            motion.set(reduceMotion ? "1" : "0")
            let app = XCUIApplication()
            app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
            app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
            app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
            app.launchEnvironment["UI_TESTS_STORM_SETUP_TRANSITION"] = "1"
            app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = appearance
            if reduceMotion {
                app.launchArguments += [
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
                ]
            }
            app.launch()
            defer { app.terminate() }

            let advance = app.buttons["storm-setup-fixture-advance"]
            XCTAssertTrue(advance.waitForExistence(timeout: 10))
            XCTAssertEqual(advance.value as? String, reduceMotion ? "Reduce Motion on" : "Reduce Motion off")

            let scroll = app.scrollViews["summary-scroll"]
            let status = app.descendants(matching: .any)["summary-storm-setup-status-card"]
            let guidance = app.buttons["summary-storm-setup-card"]
            let activity = NSPredicate(format: "value CONTAINS %@", "Refreshing Storm Setup")

            func revealCard(_ card: XCUIElement) {
                scrollUntilHittable(card, in: scroll)
                // At accessibility sizes the header alone may be hittable while the body is below the fold.
                scroll.swipeUp()
                XCTAssertLessThanOrEqual(card.frame.maxY, scroll.frame.maxY - 24)
            }

            scroll.swipeUp()
            revealCard(status)
            let analyzing = XCTNSPredicateExpectation(predicate: activity, object: status)
            XCTAssertEqual(XCTWaiter.wait(for: [analyzing], timeout: 4), .completed)
            XCTAssertTrue((status.value as? String ?? "").contains("Analyzing your storm setup"))
            XCTAssertFalse(guidance.exists)
            attachScreenshot(app, named: "storm-setup-\(appearance)-analyzing")

            XCTAssertTrue(advance.isHittable, "The fixture control must be tappable while the card is visible.")
            advance.tap()
            XCTAssertTrue(guidance.waitForExistence(timeout: 5))
            XCTAssertFalse(status.exists)
            revealCard(guidance)
            let refreshing = XCTNSPredicateExpectation(predicate: activity, object: guidance)
            XCTAssertEqual(XCTWaiter.wait(for: [refreshing], timeout: 4), .completed)
            XCTAssertTrue((guidance.value as? String ?? "").contains("Supportive"))
            attachScreenshot(app, named: "storm-setup-\(appearance)-refreshing-guidance")

            advance.tap()
            let idle = XCTNSPredicateExpectation(
                predicate: NSCompoundPredicate(notPredicateWithSubpredicate: activity), object: guidance
            )
            XCTAssertEqual(XCTWaiter.wait(for: [idle], timeout: 4), .completed)
            XCTAssertTrue((guidance.value as? String ?? "").contains("Supportive"))
            attachScreenshot(app, named: "storm-setup-\(appearance)-settled-guidance")
        }
    }

//  TODO: This test is broken and have tried to fix it multiple times with 5.4 mini and 5.4.
//        Spend some time looking at this later, and determine if/how to fix. We may not need
//        it since I'm debating actually showing atmospheric conditions and storm setup.

//    @MainActor
//    func testDisablingStormSetupRestoresAtmosphericConditions() throws {
//        let app = launchStormSetupFixtureApp(colorScheme: nil)
//
//        let todayTab = app.tabBars.buttons["Today"]
//        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected Today tab to exist.")
//        let summaryScrollView = app.scrollViews["summary-scroll"]
//        XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected Summary scroll view to exist.")
//
//        let stormSetupCard = app.buttons["summary-storm-setup-card"]
//        scrollUntilHittable(stormSetupCard, in: summaryScrollView)
//        XCTAssertTrue(stormSetupCard.waitForExistence(timeout: 10), "Expected Storm Setup card to be visible before disabling it.")
//        XCTAssertFalse(app.otherElements["summary-atmospheric-conditions"].exists, "Did not expect Atmospheric Conditions while Storm Setup is enabled.")
//
//        let settingsTab = app.tabBars.buttons["Settings"]
//        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Expected Settings tab to exist.")
//        settingsTab.tap()
//
//        let settingsScrollView = app.scrollViews["settings-scroll"]
//        XCTAssertTrue(settingsScrollView.waitForExistence(timeout: 10), "Expected Settings scroll view to exist.")
//
//        let stormSetupToggle = app.switches["settings-storm-setup-toggle"]
//        scrollUntilHittable(stormSetupToggle, in: settingsScrollView)
//        XCTAssertTrue(stormSetupToggle.waitForExistence(timeout: 10), "Expected the Storm Setup toggle to exist.")
//        let stormSetupFrame = stormSetupToggle.frame
//        let stormSetupTapPoint = app.coordinate(
//            withNormalizedOffset: CGVector(
//                dx: (stormSetupFrame.maxX - 8) / app.frame.width,
//                dy: stormSetupFrame.midY / app.frame.height
//            )
//        )
//        stormSetupTapPoint.tap()
//
//        todayTab.tap()
//        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected to return to Today without relaunching.")
//        XCTAssertFalse(app.buttons["summary-storm-setup-card"].exists, "Expected Storm Setup to disappear after disabling it.")
//        XCTAssertTrue(app.otherElements["summary-atmospheric-conditions"].waitForExistence(timeout: 10), "Expected Atmospheric Conditions to return after disabling Storm Setup.")
//        XCTAssertFalse(app.buttons["Get Started"].exists, "Did not expect the app to relaunch into onboarding.")
//
//        settingsTab.tap()
//        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Expected to return to Settings without relaunching.")
//
//        let refreshedStormSetupToggle = app.switches["settings-storm-setup-toggle"]
//        scrollUntilHittable(refreshedStormSetupToggle, in: settingsScrollView)
//        XCTAssertTrue(refreshedStormSetupToggle.waitForExistence(timeout: 10), "Expected the Storm Setup toggle to remain visible after returning to Settings.")
//        XCTAssertTrue(
//            waitForToggleValue(refreshedStormSetupToggle, equals: "0"),
//            "Expected the Storm Setup toggle to be off."
//        )
//
//        saveScreenshot(app, named: "storm-setup-atmospheric-fallback")
//    }

    @MainActor
    func testStormSetupRemainsUsableAtAccessibilityTextSize() throws {
        let app = launchStormSetupFixtureApp(
            colorScheme: nil,
            accessibilityTextSize: true,
            emptyAlerts: true
        )

        let todayTab = app.tabBars.buttons["Today"]
        XCTAssertTrue(todayTab.waitForExistence(timeout: 10), "Expected Today tab to exist at accessibility text sizes.")

        let summaryScrollView = app.scrollViews["summary-scroll"]
        XCTAssertTrue(summaryScrollView.waitForExistence(timeout: 10), "Expected Summary scroll view to exist at accessibility text sizes.")

        let emptyAlertsRail = app.staticTexts["summary-local-alerts-no-active-rail"]
        let stormSetupCard = app.buttons["summary-storm-setup-card"]
        scrollUntilHittable(emptyAlertsRail, in: summaryScrollView)
        scrollUntilHittable(stormSetupCard, in: summaryScrollView)
        XCTAssertTrue(emptyAlertsRail.waitForExistence(timeout: 10), "Expected the empty Local Alerts state at accessibility text sizes.")
        XCTAssertTrue(
            emptyAlertsRail.label.contains("No active alerts for your location"),
            "Expected the complete empty-state message to remain accessible."
        )
        XCTAssertTrue(stormSetupCard.waitForExistence(timeout: 10), "Expected Storm Setup card to remain reachable at accessibility text sizes.")
        XCTAssertTrue(stormSetupCard.label.contains("Storm Setup"))
        XCTAssertTrue((stormSetupCard.value as? String ?? "").contains("Supportive"))

        stormSetupCard.tap()

        let detailTitle = app.navigationBars["Storm Setup"]
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 10), "Expected Storm Setup detail to open at accessibility text sizes.")

        let detailScrollView = app.scrollViews["storm-setup-detail"]
        XCTAssertTrue(detailScrollView.waitForExistence(timeout: 10), "Expected Storm Setup detail scroll view to exist at accessibility text sizes.")

        let ingredientsHeading = app.staticTexts["Ingredients"]
        scrollUntilHittable(ingredientsHeading, in: detailScrollView)
        XCTAssertTrue(ingredientsHeading.exists, "Expected ingredients to remain present at accessibility text sizes.")

        let fuelAndInstability = app.staticTexts["Fuel & Instability"]
        scrollUntilHittable(fuelAndInstability, in: detailScrollView)
        XCTAssertTrue(fuelAndInstability.exists, "Expected detailed ingredients to remain reachable by scrolling at accessibility text sizes.")
        XCTAssertTrue(
            app.otherElements["Mixed-layer CAPE. 1,825."].exists,
            "Expected detailed ingredient labels and values to remain accessible at accessibility text sizes."
        )

        let guidanceInfo = app.buttons["storm-setup-guidance-info"]
        XCTAssertTrue(guidanceInfo.waitForExistence(timeout: 10), "Expected guidance info to remain reachable at accessibility text sizes.")

        assertStormSetupDetailIncludesProfileAnalysis(in: app, detailScrollView: detailScrollView)
        saveScreenshot(app, named: "storm-setup-detail-ax")
    }

    @MainActor
    func testAlertDetailVoiceOverKeepsFullInstructionAndSummaryText() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()

        let alertRow = app.buttons["alert-center-watch-row-ui-test-watch-001"]
        XCTAssertTrue(alertRow.waitForExistence(timeout: 10), "Expected seeded alert row to appear.")
        alertRow.tap()

        XCTAssertTrue(app.navigationBars["Weather Alert"].waitForExistence(timeout: 10), "Expected alert detail to open.")

        let fullInstruction = "Seek shelter immediately if threatening weather approaches, move to an interior room on the lowest floor, and stay away from windows until the warning is lifted."
        let fullSummary = "UI test watch description for navigation and sheet validation. This longer summary text is used to verify that VoiceOver announces the full visible weather content without replacing it with a generic label."

        let instructionText = app.staticTexts.matching(NSPredicate(format: "label == %@", fullInstruction)).firstMatch
        let summaryText = app.staticTexts.matching(NSPredicate(format: "label == %@", fullSummary)).firstMatch

        XCTAssertTrue(
            instructionText.waitForExistence(timeout: 10),
            "Expected the full instruction text to remain accessible."
        )
        XCTAssertTrue(
            summaryText.waitForExistence(timeout: 10),
            "Expected the full summary text to remain accessible."
        )
        XCTAssertFalse(app.staticTexts["Instructions"].exists, "Did not expect a generic accessibility label to replace instruction text.")
        XCTAssertFalse(app.staticTexts["Summary"].exists, "Did not expect a generic accessibility label to replace summary text.")
    }

    @MainActor
    func testAlertCenterOrdersWarningsBeforeWatchesAndMesoscaleDiscussions() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()

        let warningRow = app.descendants(matching: .any)["alert-center-watch-row-ui-test-warning-001"]
        let watchRow = app.buttons["alert-center-watch-row-ui-test-watch-001"]
        let mesoRow = app.descendants(matching: .any)["alert-center-meso-row-1893"]

        XCTAssertTrue(warningRow.waitForExistence(timeout: 10), "Expected seeded warning row to appear.")
        XCTAssertTrue(watchRow.waitForExistence(timeout: 10), "Expected seeded watch row to appear.")
        XCTAssertTrue(mesoRow.waitForExistence(timeout: 10), "Expected seeded mesoscale row to appear.")

        XCTAssertLessThan(warningRow.frame.minY, watchRow.frame.minY, "Expected warnings to appear before watches.")
        XCTAssertLessThan(watchRow.frame.minY, mesoRow.frame.minY, "Expected watches to appear before mesoscale discussions.")

        XCTAssertTrue(
            warningRow.label.contains("Severe Thunderstorm Warning"),
            "Expected the seeded warning title to remain part of the accessibility label."
        )
        XCTAssertTrue(
            mesoRow.label.contains("Mesoscale Discussion 1893"),
            "Expected the mesoscale row label to identify the discussion type."
        )

        warningRow.tap()
        XCTAssertTrue(app.navigationBars["Weather Alert"].waitForExistence(timeout: 10), "Expected warning row tap to push detail.")

        let backButton = app.navigationBars["Weather Alert"].buttons["Active Alerts"]
        XCTAssertTrue(backButton.waitForExistence(timeout: 10), "Expected back button to return to the alert list.")
        backButton.tap()

        XCTAssertTrue(app.navigationBars["Active Alerts"].waitForExistence(timeout: 10), "Expected back navigation to return to the alert list.")
    }

    @MainActor
    func testAlertCenterRowsRemainReadableAtAccessibilityTextSizes() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()

        let alertList = app.collectionViews.firstMatch
        XCTAssertTrue(alertList.waitForExistence(timeout: 10), "Expected the Alert Center list to remain scrollable at accessibility text sizes.")
        let warningRow = app.descendants(matching: .any)["alert-center-watch-row-ui-test-warning-001"]
        scrollUntilHittable(warningRow, in: alertList, timeout: 20)
        XCTAssertTrue(warningRow.exists, "Expected seeded warning row to appear at accessibility text sizes.")
        XCTAssertGreaterThanOrEqual(warningRow.frame.size.height, 44, "Expected warning row touch target to meet the 44-point minimum.")

        let mesoRow = app.descendants(matching: .any)["alert-center-meso-row-1893"]
        scrollUntilHittable(mesoRow, in: alertList, timeout: 20)
        XCTAssertTrue(mesoRow.exists, "Expected seeded mesoscale row to remain reachable at accessibility text sizes.")
        XCTAssertGreaterThanOrEqual(mesoRow.frame.size.height, 44, "Expected mesoscale row touch target to meet the 44-point minimum.")
    }

    @MainActor
    func testAlertCenterMesoscaleInfoBubbleOpensExplanationPopover() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()

        let infoButton = app.buttons["alert-center-meso-info-button"]
        XCTAssertTrue(infoButton.waitForExistence(timeout: 10), "Expected mesoscale info bubble button to appear.")
        XCTAssertGreaterThanOrEqual(infoButton.frame.size.width, 44, "Expected mesoscale info bubble touch target to meet the 44-point minimum.")
        XCTAssertGreaterThanOrEqual(infoButton.frame.size.height, 44, "Expected mesoscale info bubble touch target to meet the 44-point minimum.")

        infoButton.tap()

        let explanation = app.staticTexts["alert-center-meso-tip-body"]
        XCTAssertTrue(explanation.waitForExistence(timeout: 10), "Expected mesoscale explanation popover to appear.")
        XCTAssertTrue(
            explanation.label.contains("A mesoscale discussion is a short forecast from the National Weather Service."),
            "Expected the popover to show the friendly mesoscale explanation."
        )
    }

    @MainActor
    func testAlertCenterSecondAlertTapPushesExpectedDetailAndBackReturnsToList() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launch()

        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected Alerts tab to exist.")
        alertsTab.tap()

        let secondAlertRow = app.buttons["alert-center-watch-row-ui-test-watch-002"]
        XCTAssertTrue(secondAlertRow.waitForExistence(timeout: 10), "Expected second seeded alert row to appear.")
        secondAlertRow.tap()

        XCTAssertTrue(app.navigationBars["Weather Alert"].waitForExistence(timeout: 10), "Expected second alert tap to push detail.")
        XCTAssertTrue(
            app.staticTexts["Fire Weather Watch"].waitForExistence(timeout: 10),
            "Expected detail to show the second alert, not a stale first alert selection."
        )

        let backButton = app.navigationBars["Weather Alert"].buttons["Active Alerts"]
        XCTAssertTrue(backButton.waitForExistence(timeout: 10), "Expected back button to return to the alert list.")
        backButton.tap()

        XCTAssertTrue(app.navigationBars["Active Alerts"].waitForExistence(timeout: 10), "Expected Back to return to the alert list.")
        XCTAssertTrue(secondAlertRow.waitForExistence(timeout: 10), "Expected second alert row to remain available after returning.")
        XCTAssertFalse(app.navigationBars["Weather Alert"].exists, "Back should not reveal a queued stale alert detail.")
    }

    @MainActor
    func testSummaryReliabilityRailOpensExplanationSheetAndNotNowDismisses() throws {
        resetReliabilityLedgerDefaults()
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_FORCE_RELIABILITY_RAIL"] = "1"
        app.launch()

        let rail = app.buttons["summary-reliability-rail"]
        XCTAssertTrue(rail.waitForExistence(timeout: 10), "Expected reliability rail in Summary.")
        rail.tap()

        let sheetTitle = app.navigationBars["Enable Always"]
        XCTAssertTrue(sheetTitle.waitForExistence(timeout: 10), "Expected reliability explanation sheet.")

        let statusRow = app.otherElements["summary-reliability-status-row"]
        XCTAssertTrue(statusRow.waitForExistence(timeout: 10), "Expected Current/Recommended status row in sheet.")

        let notNowButton = app.buttons["summary-reliability-sheet-not-now"]
        XCTAssertTrue(notNowButton.waitForExistence(timeout: 10), "Expected Not Now action in reliability sheet.")
        notNowButton.tap()

        XCTAssertTrue(rail.waitForNonExistence(timeout: 10), "Expected same-day suppression to keep rail hidden after dismissal.")
        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected app to remain on Summary after dismissal.")
    }

    @MainActor
    func testSummaryReliabilityRailPrimaryAndDismissActionsAreIndependentButtons() throws {
        resetReliabilityLedgerDefaults()
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_FORCE_RELIABILITY_RAIL"] = "1"
        app.launch()

        let railButton = app.buttons["summary-reliability-rail"]
        XCTAssertTrue(railButton.waitForExistence(timeout: 10), "Expected primary reliability rail button in Summary.")

        let notNowButton = app.buttons["summary-reliability-not-now"]
        XCTAssertTrue(notNowButton.waitForExistence(timeout: 10), "Expected Not Now button in Summary reliability rail.")

        notNowButton.tap()

        XCTAssertTrue(app.tabBars.buttons["Today"].waitForExistence(timeout: 10), "Expected app to remain on Summary after dismissing the rail.")
        XCTAssertFalse(
            app.navigationBars["Enable Always"].exists,
            "Tapping Not Now on the rail must not open the explanation sheet."
        )
        XCTAssertTrue(railButton.waitForNonExistence(timeout: 10), "Expected same-day suppression to hide the rail after dismissal.")
    }

    @MainActor
    private func completeOnboardingIfNeeded(in app: XCUIApplication) {
        if app.buttons["Get Started"].waitForExistence(timeout: 2) {
            app.buttons["Get Started"].tap()
        }

        if app.buttons["I Understand"].waitForExistence(timeout: 2) {
            app.buttons["I Understand"].tap()
        }

        if app.buttons["Skip for Now"].waitForExistence(timeout: 2) {
            app.buttons["Skip for Now"].tap()
        }

        if app.buttons["Skip for Now"].waitForExistence(timeout: 2) {
            app.buttons["Skip for Now"].tap()
        }
    }

    @MainActor
    private func dismissBlockingSheetsIfNeeded(in app: XCUIApplication) {
        if app.buttons["I Understand"].waitForExistence(timeout: 2) {
            app.buttons["I Understand"].tap()
        }

        if app.buttons["Skip for Now"].waitForExistence(timeout: 2) {
            app.buttons["Skip for Now"].tap()
        }
    }

    @MainActor
    private func assertLayerSelection(
        _ app: XCUIApplication,
        pickerButton: XCUIElement,
        layerLabel: String,
        expectedValue: String
    ) {
        let currentValue = pickerButton.value as? String ?? ""
        pickerButton.tap()

        XCTAssertFalse(app.buttons["Close"].waitForExistence(timeout: 2), "Expected the map layer chooser to open as a menu, not a sheet.")
        XCTAssertTrue(warningOverlayToggle(in: app).waitForExistence(timeout: 10), "Expected the warning overlay toggle to remain reachable.")

        let selectedOption = menuOption(in: app, titled: currentValue)
        XCTAssertTrue(selectedOption.waitForExistence(timeout: 10), "Expected the current layer option to remain accessible in the menu.")
        XCTAssertTrue(selectedOption.isSelected, "Expected the current layer option to expose native selected state.")
        XCTAssertFalse(selectedOption.label.localizedCaseInsensitiveContains("selected"), "Did not expect the selected state to be baked into the label.")

        tapLayerOption(app, titled: layerLabel)

        XCTAssertTrue(pickerButton.waitForExistence(timeout: 10), "Expected picker button to remain available after dismissal.")
        XCTAssertEqual(pickerButton.value as? String, expectedValue, "Expected map picker to report \(expectedValue) after selecting \(layerLabel).")
    }

    @MainActor
    private func tapLayerOption(_ app: XCUIApplication, titled title: String) {
        let directButton = app.buttons[title].firstMatch
        if directButton.waitForExistence(timeout: 5) {
            directButton.tap()
            return
        }

        let directMenuItem = app.menuItems[title].firstMatch
        if directMenuItem.waitForExistence(timeout: 5) {
            directMenuItem.tap()
            return
        }

        let pickerRow = app.buttons["Map layer"].firstMatch
        if pickerRow.waitForExistence(timeout: 5) {
            pickerRow.tap()
        } else {
            let pickerMenuItem = app.menuItems["Map layer"].firstMatch
            XCTAssertTrue(pickerMenuItem.waitForExistence(timeout: 10), "Expected the map layer submenu.")
            pickerMenuItem.tap()
        }

        let nestedButton = app.buttons[title].firstMatch
        if nestedButton.waitForExistence(timeout: 10) {
            nestedButton.tap()
            return
        }

        let nestedMenuItem = app.menuItems[title].firstMatch
        XCTAssertTrue(nestedMenuItem.waitForExistence(timeout: 10), "Expected layer option \(title).")
        nestedMenuItem.tap()
    }

    @MainActor
    private func warningOverlayToggle(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Show Active Alerts"))
            .firstMatch
    }

    @MainActor
    private func menuOption(in app: XCUIApplication, titled title: String) -> XCUIElement {
        let directButton = app.buttons[title].firstMatch
        if directButton.exists {
            return directButton
        }

        let directMenuItem = app.menuItems[title].firstMatch
        if directMenuItem.exists {
            return directMenuItem
        }

        return app.staticTexts[title].firstMatch
    }

    @MainActor
    private func saveScreenshot(_ app: XCUIApplication, named name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let pngData = screenshot.pngRepresentation
        let temporaryURL = URL(fileURLWithPath: "/private/tmp/\(name).png")
        try? pngData.write(to: temporaryURL)

        let artifactsDirectory = URL(fileURLWithPath: "/Users/justin/Code/project-arcus/.artifacts", isDirectory: true)
        try? FileManager.default.createDirectory(at: artifactsDirectory, withIntermediateDirectories: true)
        let workspaceURL = artifactsDirectory.appendingPathComponent("\(name).png")
        try? pngData.write(to: workspaceURL)
    }

    @MainActor
    private func attachScreenshot(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func launchHomeForLocationPermissionScenario(mode: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = mode
        app.launch()
        return app
    }

    @MainActor
    private func simulatorReduceMotionControl() throws -> (set: (String) -> Void, restore: () -> Void) {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        let motionSetting = settings.switches["Reduce Motion"]
        if !motionSetting.exists {
            let motion = settings.staticTexts["Motion"]
            if !motion.exists {
                let accessibility = settings.staticTexts["Accessibility"]
                for _ in 0..<4 where !accessibility.isHittable {
                    settings.swipeUp()
                }
                XCTAssertTrue(accessibility.isHittable)
                accessibility.tap()
            }
            XCTAssertTrue(motion.waitForExistence(timeout: 10))
            motion.tap()
        }
        XCTAssertTrue(motionSetting.waitForExistence(timeout: 10))
        let originalMotionValue = try XCTUnwrap(motionSetting.value as? String)
        let restingFrame = motionSetting.frame
        func setReduceMotion(_ value: String) {
            settings.activate()
            guard motionSetting.value as? String != value else { return }
            // Settings can report the row while its outgoing app-switch animation still offsets it.
            let settled = XCTNSPredicateExpectation(
                predicate: NSPredicate { element, _ in (element as? XCUIElement)?.frame == restingFrame },
                object: motionSetting
            )
            guard XCTWaiter.wait(for: [settled], timeout: 5) == .completed else {
                XCTFail("Expected the Reduce Motion row to settle after switching to Settings.")
                return
            }
            // Settings exposes the full row as a switch. The control itself is at the trailing edge.
            motionSetting.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value),
                object: motionSetting
            )
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed,
                           "Expected Settings to report Reduce Motion value \(value).")
        }
        return (setReduceMotion, {
            setReduceMotion(originalMotionValue)
            settings.terminate()
        })
    }

    @MainActor
    private func launchStormSetupFixtureApp(
        colorScheme: String?,
        accessibilityTextSize: Bool = false,
        emptyAlerts: Bool = false,
        stormSetupEnabled: Bool = true,
        forceDisplay: Bool = false,
        detailedIngredientsEnabled: Bool = true,
        reduceMotion: Bool = false,
        fixture: String = "supportive"
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_STORM_SETUP_FIXTURE"] = fixture
        app.launchEnvironment["UI_TESTS_STORM_SETUP_ENABLED"] = stormSetupEnabled ? "1" : "0"
        app.launchEnvironment["UI_TESTS_DETAILED_INGREDIENTS_ENABLED"] = detailedIngredientsEnabled ? "1" : "0"
        app.launchEnvironment["UI_TESTS_STORM_SETUP_FORCE_DISPLAY"] = forceDisplay ? "1" : "0"
        app.launchEnvironment["UI_TESTS_EMPTY_ALERTS"] = emptyAlerts ? "1" : "0"

        if let colorScheme {
            app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = colorScheme
        }

        if accessibilityTextSize {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }

        if reduceMotion {
            app.launchArguments += ["-UIAccessibilityReduceMotionEnabled", "YES"]
        }

        app.launch()
        return app
    }

    @MainActor
    private func launchNoCacheResolvingFixtureApp(
        colorScheme: String?,
        accessibilityTextSize: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["UI_TESTS_FORCE_ONBOARDING_COMPLETE"] = "1"
        app.launchEnvironment["UI_TESTS_LOCATION_AUTH_MODE"] = "authorized"
        app.launchEnvironment["UI_TESTS_SUPPRESS_LOCATION_RESTRICTED_SHEET"] = "1"
        app.launchEnvironment["UI_TESTS_STATIC_HOME"] = "1"
        app.launchEnvironment["UI_TESTS_NO_CACHE_RESOLVING"] = "1"
        // The empty static fixture does not launch ingestion. Hold the resolving surface for inspection.
        app.launchEnvironment["SKYAWARE_DEBUG_SHOW_NO_CACHE_RESOLVING"] = "1"

        if let colorScheme {
            app.launchEnvironment["UI_TESTS_COLOR_SCHEME"] = colorScheme
        }

        if accessibilityTextSize {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }

        app.launch()
        return app
    }

    @MainActor
    private func assertNoCacheResolvingPresentation(in app: XCUIApplication, appearance: String) {
        let resolvingText = app.staticTexts.matching(identifier: "today-no-cache-resolving")
        let title = resolvingText.matching(NSPredicate(format: "label == %@", "Preparing your local weather picture"))
        XCTAssertTrue(
            title.firstMatch.waitForExistence(timeout: 10),
            "Expected the no-cache resolving title in \(appearance) appearance."
        )
        let alertsTab = app.tabBars.buttons["Alerts"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10), "Expected the tab bar to remain available while resolving.")
        XCTAssertTrue(
            resolvingText.matching(NSPredicate(format: "label == %@", "Checking conditions and alerts for your area."))
                .firstMatch.exists,
            "Expected the initial resolving message."
        )
        XCTAssertTrue(
            app.activityIndicators["today-no-cache-resolving"].waitForExistence(timeout: 2),
            "Expected a visible progress affordance while no accepted content is available."
        )
        XCTAssertFalse(app.scrollViews["summary-scroll"].exists, "Summary content must remain absent while resolving.")
        attachScreenshot(app, named: "today-no-cache-resolving-\(appearance)")

        alertsTab.tap()
        XCTAssertTrue(app.navigationBars["Active Alerts"].waitForExistence(timeout: 10), "Expected navigation away from Today.")
    }

    @MainActor
    private func scrollUntilHittable(_ element: XCUIElement, in scrollView: XCUIElement, timeout: TimeInterval = 8) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.isHittable {
                return
            }
            scrollView.swipeUp()
        }

        XCTAssertTrue(element.exists, "Expected \(element) to exist after scrolling.")
    }

    @MainActor
    private func assertStormSetupDetailIncludesProfileAnalysis(
        in app: XCUIApplication,
        detailScrollView: XCUIElement
    ) {
        let profileQualityHeading = app.staticTexts["Profile Quality"]
        scrollUntilHittable(profileQualityHeading, in: detailScrollView)

        XCTAssertTrue(profileQualityHeading.exists, "Expected the final profile-derived detail group to appear after scrolling.")
        XCTAssertTrue(
            app.otherElements["Supercell composite parameter. 0.7."].exists,
            "Expected a representative composite row to appear."
        )
        let effectiveLayerRow = app.otherElements["Effective layer height bounds. 850 to 1,800 meters above ground level."]
        scrollUntilHittable(effectiveLayerRow, in: detailScrollView)
        XCTAssertTrue(
            effectiveLayerRow.exists,
            "Expected the effective-layer bounds row to appear."
        )
        XCTAssertTrue(
            app.otherElements["Bunkers-right storm motion. 18 knots toward 215 degrees."].exists,
            "Expected the storm-motion row to appear."
        )
        XCTAssertTrue(app.staticTexts["Some profile details are limited."].exists, "Expected the generic profile-analysis note to appear.")
        XCTAssertFalse(app.staticTexts["pressure-level diagnostics trimmed"].exists, "Did not expect the raw profile-analysis warning text to appear.")

        let mLCAPE = app.otherElements.matching(NSPredicate(format: "label == %@", "Mixed-layer CAPE. 1,825."))
        let mLCIN = app.otherElements.matching(NSPredicate(format: "label == %@", "Mixed-layer CIN. -38."))
        let mLLCL = app.otherElements.matching(
            NSPredicate(format: "label == %@", "Mixed-layer lifted condensation level. 965.")
        )

        XCTAssertEqual(mLCAPE.count, 1, "Expected MLCAPE to appear in exactly one detail group.")
        XCTAssertEqual(mLCIN.count, 1, "Expected MLCIN to appear in exactly one detail group.")
        XCTAssertEqual(mLLCL.count, 1, "Expected MLLCL to appear in exactly one detail group.")
    }

    @MainActor
    private func waitForToggleValue(_ toggle: XCUIElement, equals expectedValue: String, timeout: TimeInterval = 8) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expectedValue)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: toggle)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func setSwitch(_ toggle: XCUIElement, to isOn: Bool) {
        let expectedValue = isOn ? "1" : "0"
        guard toggle.value as? String != expectedValue else { return }

        let xOffset: CGFloat = isOn ? 0.75 : 0.25
        toggle.coordinate(withNormalizedOffset: CGVector(dx: xOffset, dy: 0.5)).tap()

        if toggle.value as? String != expectedValue {
            toggle.tap()
        }
    }

    private func resetReliabilityLedgerDefaults() {
        guard let defaults = UserDefaults(suiteName: sharedDefaultsSuiteName) else { return }
        defaults.removeObject(forKey: reliabilityAskCountKey)
        defaults.removeObject(forKey: reliabilityLastImpressionKey)
        defaults.removeObject(forKey: reliabilityLastCountedDayKey)
        defaults.removeObject(forKey: reliabilitySuppressedDayKey)
        defaults.synchronize()
    }

    private func resetSharedLaunchState() {
        guard let defaults = UserDefaults(suiteName: sharedDefaultsSuiteName) else { return }
        defaults.removePersistentDomain(forName: sharedDefaultsSuiteName)
        defaults.synchronize()
        UserDefaults.standard.removeObject(forKey: "onboardingComplete")
        UserDefaults.standard.removeObject(forKey: "disclaimerAcceptedVersion")
        UserDefaults.standard.synchronize()
        resetReliabilityLedgerDefaults()
    }

    @MainActor
    private func configureLaunchDefaults(
        onboardingComplete: Bool,
        disclaimerAcceptedVersion: Int,
        for app: XCUIApplication
    ) {
        app.launchEnvironment["UI_TESTS_ONBOARDING_COMPLETE"] = onboardingComplete ? "1" : "0"
        app.launchEnvironment["UI_TESTS_DISCLAIMER_ACCEPTED_VERSION"] = String(disclaimerAcceptedVersion)
    }

    private func assertReliabilityAskCountEquals(_ expected: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard let defaults = UserDefaults(suiteName: sharedDefaultsSuiteName) else {
            XCTFail("Expected shared defaults suite \(sharedDefaultsSuiteName)", file: file, line: line)
            return
        }
        let value = defaults.integer(forKey: reliabilityAskCountKey)
        XCTAssertEqual(value, expected, file: file, line: line)
    }

}
