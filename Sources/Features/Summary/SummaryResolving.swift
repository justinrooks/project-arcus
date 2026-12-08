//
//  SummaryResolving.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import Foundation
import SwiftUI

enum SummarySection: Hashable {
    case conditions
    case stormRisk
    case severeRisk
    case fireRisk
    case atmosphere
    case alerts
    case outlook
}

extension SummarySection {
    static let resolveForwardSections: [SummarySection] = [
        .conditions,
        .stormRisk,
        .severeRisk,
        .fireRisk,
        .atmosphere,
        .alerts,
        .outlook,
    ]
}

struct SummaryResolutionState: Equatable {
    enum Day1Readiness {
        case untracked
        case pending
        case settled
    }

    enum LocalFireAssessment {
        case untracked
        case pending
        case terminalUnavailable
    }

    var resolvingSections: Set<SummarySection> = []
    var activeSections: Set<SummarySection> = []
    var localFireAssessment: LocalFireAssessment = .untracked
    var day1: Day1Readiness = .untracked
    var isDay1ProductResolving = false
    var isFireProductResolving = false

    var isFireRiskResolving: Bool {
        // Broad location preparation also marks Fire as resolving. Once the exact-point
        // assessment settles, only product work can make the missing risk resolve again.
        localFireAssessment == .terminalUnavailable ? isFireProductResolving : isResolving(.fireRisk)
    }

    func isResolving(_ section: SummarySection) -> Bool {
        resolvingSections.contains(section)
    }

    func isDay1Resolving(_ section: SummarySection, offline: Bool) -> Bool {
        switch day1 {
        case .pending: true
        case .settled: !offline && isDay1ProductResolving
        case .untracked: !offline && isResolving(section)
        }
    }

    func showsActivity(_ section: SummarySection) -> Bool {
        activeSections.contains(section)
    }
}

struct TodayActivityDot: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasPassedDelay = false
    @State private var isOnscreen = false

    let isActive: Bool
    let accessibilityLabel: LocalizedStringKey

    var onVisibilityChange: ((Bool) -> Void)? = nil

    private var fill: Color {
        colorScheme == .dark
            ? Color(red: 0xA0 / 255, green: 0xB1 / 255, blue: 0xBD / 255)
            : Color(red: 0x40 / 255, green: 0x54 / 255, blue: 0x62 / 255)
    }

    private var showsDot: Bool {
        isActive && hasPassedDelay && isOnscreen
    }

    var body: some View {
        Color.clear
            .frame(width: 8, height: 8)
            .overlay {
                if showsDot {
                    dot
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(accessibilityLabel))
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .animation(SkyAwareMotion.activityFade(reduceMotion), value: showsDot)
            .onScrollVisibilityChange(threshold: 0.01) { isOnscreen = $0 }
            .onChange(of: showsDot) { _, visible in onVisibilityChange?(visible) }
            .task(id: isActive) {
                hasPassedDelay = false
                guard isActive else { return }
                do {
                    try await Task.sleep(for: SkyAwareMotion.activityDelay)
                    try Task.checkCancellation()
                    hasPassedDelay = true
                } catch {
                    // SwiftUI cancels the delay when activity ends or the surface disappears.
                }
            }
    }

    @ViewBuilder
    private var dot: some View {
        if reduceMotion {
            Circle().fill(fill)
        } else {
            PhaseAnimator([false, true]) { expanded in
                Circle()
                    .fill(fill)
                    .scaleEffect(expanded ? 1 : 0.75)
                    .opacity(expanded ? 1 : 0.65)
            } animation: { _ in
                SkyAwareMotion.activityBreath
            }
        }
    }
}

enum SummaryResolveForwardStyle {
    case subtle
    case blurLift

    var opacity: Double {
        switch self {
        case .subtle:
            SkyAwareMotion.resolvingSubtleOpacity
        case .blurLift:
            SkyAwareMotion.resolvingOpacity
        }
    }

    var blur: CGFloat {
        switch self {
        case .subtle:
            0
        case .blurLift:
            SkyAwareMotion.resolvingBlur
        }
    }
}

private struct SummaryResolvingModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isResolving: Bool
    let todayContentState: TodayContentState
    let style: SummaryResolveForwardStyle

    func body(content: Content) -> some View {
        let shouldApplyResolving = isResolving && todayContentState.allowsSectionResolvingTreatment

        content
            .blur(radius: shouldApplyResolving && reduceMotion == false ? style.blur : 0)
            .opacity(shouldApplyResolving ? style.opacity : 1)
            .animation(SkyAwareMotion.resolve(reduceMotion), value: shouldApplyResolving)
    }
}

extension View {
    func summaryResolving(
        _ isResolving: Bool,
        todayContentState: TodayContentState,
        style: SummaryResolveForwardStyle = .blurLift
    ) -> some View {
        modifier(
            SummaryResolvingModifier(
                isResolving: isResolving,
                todayContentState: todayContentState,
                style: style
            )
        )
    }
}
