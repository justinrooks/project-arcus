//
//  AlertStyling.swift
//  SkyAware
//
//  Created by Justin Rooks on 1/23/26.
//

import Foundation
import SwiftUI
import UIKit

struct WarningPolygonStyle {
    let fill: UIColor
    let stroke: UIColor
}

enum WarningPolygonKind: Int, Sendable {
    case tornado = 0
    case severeThunderstorm = 1
    case flashFlood = 2

    init?(event: String) {
        switch event.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "tornado warning":
            self = .tornado
        case "severe thunderstorm warning":
            self = .severeThunderstorm
        case "flash flood warning":
            self = .flashFlood
        default:
            return nil
        }
    }

    var displayTitle: String {
        switch self {
        case .tornado:
            return "Tornado"
        case .severeThunderstorm:
            return "Severe Thunderstorm"
        case .flashFlood:
            return "Flash Flood"
        }
    }

    var accessibilityLabel: String {
        "\(displayTitle) warning"
    }

    func style(fillAlpha: CGFloat = 0.22) -> WarningPolygonStyle {
        switch self {
        case .tornado:
            return WarningPolygonStyle(
                fill: UIColor.tornadoRed.withAlphaComponent(fillAlpha),
                stroke: .tornadoRed
            )

        case .severeThunderstorm:
            return WarningPolygonStyle(
                fill: UIColor.warningYellow.withAlphaComponent(fillAlpha),
                stroke: .warningYellow
            )

        case .flashFlood:
            return WarningPolygonStyle(
                fill: UIColor.floodBlue.withAlphaComponent(fillAlpha),
                stroke: .floodBlue
            )
        }
    }
}

func styleForType(_ type: AlertType, _ eventTitle: String?) -> (String, Color) {
    switch type {
    case .watch:
        let event = eventTitle?.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        switch event {
        case "tornado watch", "tornado warning":
            return ("tornado", .tornadoRed)
        case "severe thunderstorm watch", "severe thunderstorm warning":
            return ("cloud.bolt.fill", .severeTstormWarn)
        case "flash flood warning":
            return ("water.waves", .hailBlue)
        case "flash flood watch", "flood warning", "flood watch":
            return ("water.waves", .floodBlue)
        case "blizzard warning", "snow squall warning", "winter storm warning", "ice storm warning",
             "lake effect snow warning", "winter storm watch":
            return ("cloud.snow.fill", .blue)
        case "extreme wind warning", "high wind warning", "high wind watch":
            return ("wind", .windTeal)
        case "fire warning", "red flag warning", "fire weather watch":
            return ("flame.fill", .fireWeather)
        case "blowing dust warning", "dust storm warning":
            return ("sun.dust.fill", .brown)
        case "ashfall warning", "earthquake warning", "volcano warning", "nuclear power plant warning":
            // Use a general hazard symbol where a weather glyph would misidentify the event.
            return ("exclamationmark.triangle", .red)
        default:
            return ("exclamationmark.triangle", .red)
        }
    case .mesoscale:
        return ("waveform.path.ecg.magnifyingglass", .mesoPurple)
    }
}

func warningPolygonStyle(for event: String) -> WarningPolygonStyle? {
    guard let kind = WarningPolygonKind(event: event) else { return nil }
    return kind.style()
}
