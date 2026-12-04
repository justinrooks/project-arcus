//
//  PrimaryAwarenessHeroView.swift
//  SkyAware
//
//  Created by OpenAI Codex.
//

import SwiftUI

struct PrimaryAwarenessHeroView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ScaledMetric(relativeTo: .title2) private var iconColumnWidth: CGFloat = 32
    @ScaledMetric(relativeTo: .caption) private var chevronClearance: CGFloat = 16
    @State private var acceptedHeight: CGFloat = 0
    @State private var switchesBetweenQuietAndWinter = false
    private let heroColumnSpacing: CGFloat = 14
    private let cardPadding: CGFloat = 18

    let primary: SummaryAwarenessPrimaryState
    let action: SummaryAwarenessDestination
    var showsSemanticTint: Bool = true
    var winterTiming: String? = nil
    let onOpenMapLayer: (MapLayer) -> Void
    let onOpenAlerts: () -> Void
    let onOpenWinterDetail: (Int) -> Void

    private var adaptiveLayout: SkyAwareAdaptiveLayout {
        SkyAwareAdaptiveLayout(dynamicTypeSize: dynamicTypeSize)
    }

    private var heroLayout: AnyLayout {
        adaptiveLayout.usesStackedHeroTiles
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: heroColumnSpacing))
    }

    private var hasAcceptedContent: Bool {
        switch primary {
        case .loading, .unavailable: false
        case .alert, .severe, .storm, .fire, .winter, .quiet, .quietWithWinterForecast: true
        }
    }

    var body: some View {
        let displayedContent = hasAcceptedContent && !reduceMotion
            ? [primary.title, primary.detail, alertInstruction ?? ""] : nil
        let settlesForecast = displayedContent != nil && !isAlert
        let displayedForecast = settlesForecast ? displayedContent : nil

        // Keep the settling motion outside the button/static branches so a change in
        // actionability can still settle with the rest of the awareness composition.
        KeyframeAnimator(initialValue: CGFloat(1), trigger: displayedForecast) { progress in
            let settlesWinterHandoff = settlesForecast && switchesBetweenQuietAndWinter
            let remaining = settlesWinterHandoff ? 1 - progress : 0
            ZStack(alignment: .topLeading) {
                actionContent(
                    compactPadding: primary.source == .winterImpacts ? 6 - 5 * remaining : 6,
                    anchorsQuietContent: settlesWinterHandoff && primary.isQuiet
                )
            }
            .background { heroSurface(trigger: displayedContent, accentOpacity: 1 - 0.5 * remaining) }
            .offset(y: settlesForecast ? -5 * (1 - progress) : 0)
        } keyframes: { _ in
            MoveKeyframe(settlesForecast ? 0 : 1)
            SpringKeyframe(1, duration: 0.30, spring: .smooth(duration: 0.30))
        }
        .onChange(of: primary) { previous, current in
            switchesBetweenQuietAndWinter =
                (previous.isQuiet && current.source == .winterImpacts)
                || (previous.source == .winterImpacts && current.isQuiet)
        }
    }

    private func heroSurface(trigger: [String]?, accentOpacity: Double) -> some View {
        let shape = RoundedRectangle(cornerRadius: SkyAwareRadius.large, style: .continuous)
        let tint = showsSemanticTint && primary.allowsSemanticTint ? accentColor : .clear
        return shape.fill(colorScheme == .dark ? Color.cardBackground : TodaySurfaceStyle.content(for: colorScheme))
            .overlay {
                // Settle the current tint. The outgoing severity and guidance leave immediately.
                AwarenessSemanticTint(accent: tint, isQuiet: primary.isQuiet, isHero: true)
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(
                            isAlert
                                ? accentColor.opacity(colorScheme == .dark ? 0.48 : 0.38)
                                : .primary.opacity(colorScheme == .dark ? 0.08 : (colorSchemeContrast == .increased ? 0.14 : 0.06)),
                            lineWidth: isAlert ? 1 : (colorScheme == .dark ? 0.7 : (colorSchemeContrast == .increased ? 1 : 0.5))
                        )
                    }
                    .keyframeAnimator(initialValue: 1.0, trigger: trigger) { decoration, opacity in
                        decoration.opacity(trigger == nil ? 1 : opacity)
                    } keyframes: { _ in
                        MoveKeyframe(trigger == nil ? 1.0 : 0.35)
                        CubicKeyframe(1.0, duration: 0.28)
                    }
            }
            .overlay(alignment: .topLeading) {
                Capsule(style: .continuous)
                    .fill(accentColor)
                    .opacity(accentOpacity)
                    .frame(width: 4)
                    .padding(.vertical, 16)
                    .padding(.leading, 12)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func actionContent(compactPadding: CGFloat, anchorsQuietContent: Bool) -> some View {
        let contract = primary.accessibilityContract

        if action == .none {
            heroContent(compactPadding: compactPadding, anchorsQuietContent: anchorsQuietContent)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(contract.label)
                .accessibilityValue(contract.value)
                .accessibilityIdentifier("summary-primary-awareness")
                .transition(.identity)
        } else {
            Button {
                handle(action: action)
            } label: {
                heroContent(compactPadding: compactPadding, anchorsQuietContent: anchorsQuietContent)
                    .contentShape(RoundedRectangle(cornerRadius: SkyAwareRadius.large, style: .continuous))
            }
            .buttonStyle(
                SkyAwarePressableButtonStyle(
                    cornerRadius: SkyAwareRadius.large,
                    pressedScale: 0.992,
                    pressedOverlayOpacity: 0.06
                )
            )
            .accessibilityLabel(contract.label)
            .accessibilityValue([winterTiming, contract.value].compactMap { $0 }.joined(separator: ". "))
            .accessibilityHintIfNeeded(contract.hint)
            .accessibilityIdentifier("summary-primary-awareness")
            .transition(.identity)
        }
    }

    private func heroContent(compactPadding: CGFloat, anchorsQuietContent: Bool) -> some View {
        let measuresAcceptedContent = hasAcceptedContent && !reduceMotion
        let hasMeasuredContent = measuresAcceptedContent && acceptedHeight > 0
        return VStack(alignment: .leading, spacing: 14) {
            if let timing = alertTiming {
                timingRow(timing)
            }

            heroLayout {
                Image(systemName: primary.symbolName)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .padding(.leading, 11)
                    .frame(width: iconColumnWidth, alignment: .leading)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    if primary.source == .winterImpacts {
                        Text("Winter Impacts")
                            .font(.footnote.weight(.medium))
                            .todaySupportingText()
                    }

                    Text(primary.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let winterTiming {
                        Text(winterTiming)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.winterForecastSupporting)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(primary.detail)
                        .font(.subheadline)
                        .todaySupportingText()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.trailing, action == .none ? 0 : chevronClearance)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .trailing) {
                    if action != .none {
                        AwarenessNavigationChevron(accent: accentColor)
                    }
                }
            }

            if let instruction = alertInstruction {
                Rectangle()
                    .fill(.separator.opacity(0.55))
                    .frame(height: 0.5)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text("GUIDANCE")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.5)

                    Text(instruction)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, adaptiveLayout.usesStackedHeroTiles ? 0 : iconColumnWidth + heroColumnSpacing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, cardPadding)
        .contentTransition(.identity)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { geometry in
            measuresAcceptedContent ? geometry.size.height : 0
        } action: { height in
            let resizesAcceptedContent = height > 0 && acceptedHeight > 0
            withAnimation(resizesAcceptedContent ? .smooth(duration: 0.30) : nil) {
                acceptedHeight = height
            }
        }
        // Keep the new content fully readable while the card restores its resting
        // padding. The same frame sizes the button, its surface, and the stack below.
        .padding(.top, hasMeasuredContent && !anchorsQuietContent ? compactPadding : cardPadding)
        .padding(.bottom, hasMeasuredContent ? compactPadding : cardPadding)
        .frame(minHeight: hasMeasuredContent ? acceptedHeight + 2 * cardPadding : nil,
               alignment: anchorsQuietContent ? .top : .center)
        .clipShape(RoundedRectangle(cornerRadius: SkyAwareRadius.large, style: .continuous))
    }

    @ViewBuilder
    private func timingRow(_ timing: String) -> some View {
        if adaptiveLayout.usesStackedHeroTiles {
            timingText(timing)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Spacer(minLength: 4)
                timingText(timing)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private func timingText(_ timing: String) -> some View {
        Text(timing)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isAlert: Bool {
        if case .alert = primary { return true }
        return false
    }

    private var alertTiming: String? {
        guard case let .alert(_, _, timing, _) = primary else { return nil }
        return timing
    }

    private var alertInstruction: String? {
        guard case let .alert(_, _, _, instruction) = primary else { return nil }
        return instruction
    }

    private var accentColor: Color {
        primary.accentColor
    }

    private func handle(action: SummaryAwarenessDestination) {
        switch action {
        case .alerts:
            onOpenAlerts()
        case .map(let layer):
            onOpenMapLayer(layer)
        case .winterDetail(let day):
            onOpenWinterDetail(day)
        case .none:
            break
        }
    }
}

private extension View {
    @ViewBuilder
    func accessibilityHintIfNeeded(_ hint: String?) -> some View {
        if let hint {
            accessibilityHint(hint)
        } else {
            self
        }
    }
}

// Local to the four awareness surfaces; the opaque card fill remains underneath.
struct AwarenessSemanticTint: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.self) private var environment

    let accent: Color
    let isQuiet: Bool
    var isHero: Bool = false

    private var strength: Double {
        if isQuiet {
            return colorScheme == .dark ? (isHero ? 0.24 : 0.18) : (isHero ? 0.20 : 0.15)
        }
        return colorScheme == .dark ? (isHero ? 0.20 : 0.14) : (isHero ? 0.22 : 0.16)
    }

    private var tint: Color {
        guard isQuiet else { return accent }
        let resolved = accent.resolve(in: environment)
        // Resolved components are linear sRGB. Increase quiet-background chroma toward jade
        // without changing the semantic rail, icon, or navigation accent.
        return Color(
            .sRGBLinear,
            red: Double(resolved.red) * 0.10,
            green: Double(resolved.green),
            blue: Double(resolved.blue) * 1.05
        )
    }

    var body: some View {
        LinearGradient(
            stops: isQuiet ? [
                .init(color: tint.opacity(strength), location: 0),
                .init(color: tint.opacity(strength * 0.55), location: 0.24),
                .init(color: tint.opacity(strength * 0.32), location: 0.45),
                .init(color: tint.opacity(strength * 0.15), location: 0.65),
                .init(color: tint.opacity(strength * 0.055), location: 0.82),
                .init(color: tint.opacity(strength * 0.012), location: 0.94),
                .init(color: tint.opacity(0), location: 1)
            ] : [
                .init(color: tint.opacity(strength), location: 0),
                .init(color: tint.opacity(strength * 0.5), location: colorScheme == .dark ? 0.35 : 0.28),
                .init(color: tint.opacity(0), location: colorScheme == .dark ? 0.85 : 0.72)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct AwarenessNavigationChevron: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let accent: Color

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(accent.mix(
                with: colorScheme == .dark ? .white : .black,
                by: colorScheme == .dark
                    ? (colorSchemeContrast == .increased ? 0.18 : 0.08)
                    : (colorSchemeContrast == .increased ? 0.42 : 0.32)
            ))
            .fixedSize()
            .accessibilityHidden(true)
    }
}
