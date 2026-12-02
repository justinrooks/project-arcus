import SwiftUI
import WidgetKit

struct WidgetCombinedMediumView: View {
    let snapshot: WidgetSnapshot
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var stormStyle: WidgetRiskVisualStyle {
        WidgetRiskVisualStyle.style(for: .storm, severity: snapshot.stormRisk.severity)
    }

    private var severeStyle: WidgetRiskVisualStyle {
        WidgetRiskVisualStyle.style(for: .severe, severity: snapshot.severeRisk.severity)
    }

    private var alertStyle: WidgetAlertVisualStyle? {
        snapshot.selectedAlert.map(WidgetAlertVisualStyle.style(for:))
    }

    private var location: String {
        let value = snapshot.locationSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false ? value : nil) ?? "Location unavailable"
    }

    var body: some View {
        Group {
            if case let .unavailable(message) = snapshot.availability {
                WidgetUnavailableStateView(message: message)
                    .padding(12)
            } else {
                if dynamicTypeSize.isAccessibilitySize {
                    // Keep all risk context legible within the medium widget’s fixed bounds.
                    accessibleContent
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .padding(12)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(accessibilitySummary)
                } else {
                    content
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(accessibilitySummary)
                }
            }
        }
        .containerBackground(for: .widget) {
            WidgetSurfaceStyle.baseColor(isDark: colorScheme == .dark)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 7) {
            contextRow
            primaryAwareness
                .frame(maxHeight: .infinity, alignment: .top)

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.2 : 0.14))
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack(alignment: .top, spacing: 9) {
                riskSummary(title: "Storm Risk", value: snapshot.stormRisk.label, tint: stormStyle.tint)
                riskSummary(title: "Severe Risk", value: snapshot.severeRisk.label, tint: severeStyle.tint)
                riskSummary(
                    title: "Fire Risk",
                    value: snapshot.scopedFireRisk?.label ?? "--",
                    tint: snapshot.scopedFireRisk.map { WidgetFireRiskVisualStyle.style(for: $0.severity).tint } ?? Color.secondary
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var contextRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("SkyAware")
                .font(.caption.weight(.bold))
                .foregroundStyle(.primary)
            locationLabel
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 8)
    }

    private var locationLabel: some View {
        Label(location, systemImage: "mappin")
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            .minimumScaleFactor(0.8)
    }

    private var accessibleContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(snapshot.selectedAlert?.title ?? emptyAlertTitle)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Text("Storm: \(snapshot.stormRisk.label) · Severe: \(snapshot.severeRisk.label) · Fire: \(snapshot.scopedFireRisk?.label ?? "--")")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var emptyAlertTitle: String {
        snapshot.alertFreshness?.state == .fresh
            ? String(localized: "No local alerts") : String(localized: "Local alerts unavailable")
    }

    private var primaryAwareness: some View {
        let title = snapshot.selectedAlert?.title ?? emptyAlertTitle
        let tint = alertStyle?.tint ?? (snapshot.stormRisk.severity > 0 ? stormStyle.tint : severeStyle.tint)
        let fallbackIcon = snapshot.alertFreshness?.state == .fresh ? "checkmark.shield" : "questionmark.shield"
        let icon = alertStyle?.icon ?? (snapshot.stormRisk.severity > 0 ? stormStyle.icon : fallbackIcon)

        return HStack(alignment: .center, spacing: 9) {
            Capsule()
                .fill(tint)
                .frame(width: 3)
                .accessibilityHidden(true)
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let subtitle = primarySubtitle {
                    Text(subtitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if snapshot.hiddenAlertCount > 0 {
                Text("+\(snapshot.hiddenAlertCount) more")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var primarySubtitle: String? {
        if let alert = snapshot.selectedAlert {
            guard let issuedAt = alert.issuedAt else { return alert.typeLabel }
            if let end = alert.validEnd {
                return "\(alert.typeLabel) · Ends \(Self.relativeFormatter.localizedString(for: end, relativeTo: .now))"
            }
            return "\(alert.typeLabel) · Issued \(Self.relativeFormatter.localizedString(for: issuedAt, relativeTo: .now))"
        }
        return snapshot.stormRisk.severity > 0 ? "Storm risk remains elevated" : nil
    }

    private func riskSummary(title: String, value: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(tint)
                .frame(width: 3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Text(value)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.68)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessibilitySummary: String {
        var parts = ["SkyAware", location]
        if let alert = snapshot.selectedAlert {
            parts.append("Alert \(alert.title)")
            if snapshot.hiddenAlertCount > 0 { parts.append("Plus \(snapshot.hiddenAlertCount) more alerts") }
        } else {
            parts.append(emptyAlertTitle)
            if let primarySubtitle { parts.append(primarySubtitle) }
        }
        parts.append("Storm Risk \(snapshot.stormRisk.label)")
        parts.append("Severe Risk \(snapshot.severeRisk.label)")
        parts.append("Fire Risk \(snapshot.scopedFireRisk?.label ?? "unavailable")")
        return parts.joined(separator: ". ")
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}
