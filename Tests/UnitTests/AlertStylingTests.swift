import Testing
import SwiftUI
import UIKit
@testable import SkyAware

@Suite("Alert styling")
struct AlertStylingTests {
    private static let supportedEvents: [(String, String, Color)] = [
        ("Tornado Warning", "tornado", Color.tornadoRed),
        ("Tornado Watch", "tornado", Color.tornadoRed),
        ("Severe Thunderstorm Warning", "cloud.bolt.fill", Color.severeTstormWarn),
        ("Severe Thunderstorm Watch", "cloud.bolt.fill", Color.severeTstormWarn),
        ("Flash Flood Warning", "water.waves", Color.hailBlue),
        ("Flash Flood Watch", "water.waves", Color.floodBlue),
        ("Flood Warning", "water.waves", Color.floodBlue),
        ("Flood Watch", "water.waves", Color.floodBlue),
        ("Blizzard Warning", "cloud.snow.fill", Color.blue),
        ("Snow Squall Warning", "cloud.snow.fill", Color.blue),
        ("Winter Storm Warning", "cloud.snow.fill", Color.blue),
        ("Ice Storm Warning", "cloud.snow.fill", Color.blue),
        ("Lake Effect Snow Warning", "cloud.snow.fill", Color.blue),
        ("Winter Storm Watch", "cloud.snow.fill", Color.blue),
        ("Extreme Wind Warning", "wind", Color.windTeal),
        ("High Wind Warning", "wind", Color.windTeal),
        ("High Wind Watch", "wind", Color.windTeal),
        ("Fire Warning", "flame.fill", Color.fireWeather),
        ("Red Flag Warning", "flame.fill", Color.fireWeather),
        ("Fire Weather Watch", "flame.fill", Color.fireWeather),
        ("Blowing Dust Warning", "sun.dust.fill", Color.brown),
        ("Dust Storm Warning", "sun.dust.fill", Color.brown),
        ("Ashfall Warning", "exclamationmark.triangle", Color.red),
        ("Earthquake Warning", "exclamationmark.triangle", Color.red),
        ("Volcano Warning", "exclamationmark.triangle", Color.red),
        ("Nuclear Power Plant Warning", "exclamationmark.triangle", Color.red),
    ]

    @Test("Supported NWS alerts use their intended symbol and accent", arguments: supportedEvents)
    func stylesSupportedEvent(title: String, symbol: String, accent: Color) {
        let normalizedVariant = "  \(title.uppercased().replacingOccurrences(of: " ", with: "  "))\n"
        for event in [title, normalizedVariant] {
            let style = styleForType(.watch, event)
            #expect(style.0 == symbol)
            #expect(style.1 == accent)
            #expect(UIImage(systemName: style.0) != nil)
        }
    }

    @Test("Unrecognized and unclassified events retain the generic alert style", arguments: [
        "Unknown Warning", "Unknown Watch", "Winter Weather Advisory", "Flood Statement", "", nil
    ] as [String?])
    func stylesFallback(title: String?) {
        let style = styleForType(.watch, title)
        #expect(style.0 == "exclamationmark.triangle")
        #expect(style.1 == .red)
    }

    @Test("Mesoscale styling is independent of the supplied title")
    func stylesMesoscale() {
        let style = styleForType(.mesoscale, "Winter Storm Warning")
        #expect(style.0 == "waveform.path.ecg.magnifyingglass")
        #expect(style.1 == .mesoPurple)
    }

    @Test("Warning polygon styling uses tornado red")
    func warningPolygonStyle_usesTornadoRed() {
        let style = warningPolygonStyle(for: "Tornado Warning")
        let expected = rgba(.tornadoRed)

        #expect(style != nil)
        guard let style else { return }

        #expect(rgba(style.stroke) == expected)
        #expect(rgba(style.fill).red == expected.red)
        #expect(rgba(style.fill).green == expected.green)
        #expect(rgba(style.fill).blue == expected.blue)
        #expect(abs(rgba(style.fill).alpha - 0.22) < 0.001)
    }

    @Test("Warning polygon styling uses yellow for severe thunderstorm warnings")
    func warningPolygonStyle_usesYellowForSevereThunderstormWarning() {
        let style = warningPolygonStyle(for: "Severe Thunderstorm Warning")
        let expected = rgba(.warningYellow)

        #expect(style != nil)
        guard let style else { return }

        #expect(rgba(style.stroke) == expected)
        #expect(rgba(style.fill).red == expected.red)
        #expect(rgba(style.fill).green == expected.green)
        #expect(rgba(style.fill).blue == expected.blue)
        #expect(abs(rgba(style.fill).alpha - 0.22) < 0.001)
    }

    @Test("Warning polygon styling uses blue for flash flood warnings")
    func warningPolygonStyle_usesBlueForFlashFloodWarning() {
        let style = warningPolygonStyle(for: "Flash Flood Warning")
        let expected = rgba(.floodBlue)

        #expect(style != nil)
        guard let style else { return }

        #expect(rgba(style.stroke) == expected)
        #expect(rgba(style.fill).red == expected.red)
        #expect(rgba(style.fill).green == expected.green)
        #expect(rgba(style.fill).blue == expected.blue)
        #expect(abs(rgba(style.fill).alpha - 0.22) < 0.001)
    }

    @Test("Warning polygon styling ignores unsupported warning titles")
    func warningPolygonStyle_ignoresUnsupportedWarnings() {
        #expect(warningPolygonStyle(for: "Tornado Watch") == nil)
    }

    @Test("Watch status chips share the neutral metadata tint")
    func watchStatusChipsShareTheNeutralMetadataTint() {
        let lightSeverity = rgba(WatchChipKind.severity("Severe").tint(for: .light), scheme: .light)
        let lightCertainty = rgba(WatchChipKind.certainty("Likely").tint(for: .light), scheme: .light)
        let lightUrgency = rgba(WatchChipKind.urgency("Immediate").tint(for: .light), scheme: .light)

        #expect(lightSeverity == lightCertainty)
        #expect(lightCertainty == lightUrgency)

        let darkSeverity = rgba(WatchChipKind.severity("Severe").tint(for: .dark), scheme: .dark)
        let darkCertainty = rgba(WatchChipKind.certainty("Likely").tint(for: .dark), scheme: .dark)
        let darkUrgency = rgba(WatchChipKind.urgency("Immediate").tint(for: .dark), scheme: .dark)

        #expect(darkSeverity == darkCertainty)
        #expect(darkCertainty == darkUrgency)
    }

    private func rgba(_ color: UIColor) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue, alpha)
    }

    private func rgba(_ color: Color, scheme: ColorScheme) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        let resolved = UIColor(color)
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light))

        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue, alpha)
    }
}
