//
//  SkyAwareMotion.swift
//  SkyAware
//
//  Created by OpenAI Codex on 4/18/26.
//

import SwiftUI

enum SkyAwareMotion {
    static let resolvingBlur: CGFloat = 1.8
    static let resolvingOpacity: Double = 0.90
    static let resolvingSubtleOpacity: Double = 0.94
    static let placeholderOpacity: Double = 0.90

    static let ambientPulseDuration: Double = 3.0
    static let ambientDriftDuration: Double = 10.0

    static let activityDelay: Duration = .milliseconds(400)
    static let activityBreath = Animation.easeInOut(duration: 1.25)

    static func activityFade(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.2)
    }

    static func resolve(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.45)
    }

    static func settle(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.35)
    }

    static func message(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.30)
    }

    static func press(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.18)
    }

    static func disclosure(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.28)
    }

    static func layerChange(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.32)
    }

    static func onboardingStep(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .default
    }

    static func toastPresentation(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.8)
    }

    static func toastTransition(edge: Edge, reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }

        return .asymmetric(
            insertion: .move(edge: edge).combined(with: .opacity),
            removal: .move(edge: edge).combined(with: .opacity)
        )
    }
}
