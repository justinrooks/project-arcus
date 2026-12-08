//
//  StormSetupSummaryStatusCard.swift
//  SkyAware
//

import SwiftUI

struct StormSetupSummaryStatusCard: View {
    @State private var showsAnalysisActivity = false

    let presentation: StormSetupSummaryStatusPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            StormSetupSummaryHeader(isActive: presentation.showsProgress) {
                showsAnalysisActivity = $0
            }

            HStack(alignment: .top, spacing: 10) {
                if !presentation.showsProgress {
                    Image(systemName: presentation.symbolName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(presentation.message)
                        .font(.subheadline)
                        .todaySupportingText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .todayCardBackground(cornerRadius: SkyAwareRadius.card)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Storm Setup")
        .accessibilityValue(
            showsAnalysisActivity && presentation.showsProgress
                ? String(localized: "\(presentation.accessibilityValue). Refreshing Storm Setup")
                : presentation.accessibilityValue
        )
        .accessibilityIdentifier("summary-storm-setup-status-card")
    }
}

#Preview("Storm Setup Status - Analyzing Light") {
    StormSetupSummaryStatusCard(presentation: .init(
        title: "Analyzing your storm setup",
        message: "Checking local ingredients and guidance for your area.",
        symbolName: "cloud.bolt.fill",
        showsProgress: true
    ))
    .padding()
    .background(.skyAwareBackground)
}

#Preview("Storm Setup Status - No Notable Dark") {
    StormSetupSummaryStatusCard(presentation: .init(
        title: "No notable storm setup",
        message: "Current guidance does not show a notable storm setup for your area.",
        symbolName: "checkmark.circle"
    ))
    .padding()
    .background(.skyAwareBackground)
    .preferredColorScheme(.dark)
}

#Preview("Storm Setup Status - Analysis Not Needed Accessibility") {
    StormSetupSummaryStatusCard(presentation: .init(
        title: "Analysis not needed",
        message: "Current conditions do not call for a Storm Setup analysis.",
        symbolName: "cloud.sun"
    ))
    .padding()
    .background(.skyAwareBackground)
    .environment(\.dynamicTypeSize, .accessibility1)
}
