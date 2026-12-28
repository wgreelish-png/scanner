import SwiftUI

/// Existing PSA/deep links enter the Graded mode of the combined page.
struct ResearchView: View {
    let card: CardCandidate
    let grader: String
    let grade: String
    private let provider: any ResearchProviding
    init(card: CardCandidate, grader: String = "RAW", grade: String = "Raw",
         provider: any ResearchProviding = ConfiguredResearchProvider()) {
        self.card = card; self.grader = grader; self.grade = grade; self.provider = provider
    }
    var body: some View {
        CardResearchView(card: card, initialSection: .graded, grader: grader, grade: grade, research: provider)
    }
}

/// Full grade details and returned daily history; selections remain local.
struct GradedResearchContent: View {
    @Bindable var model: ResearchModel
    var body: some View {
        Section("Grade") {
            if model.loading { ProgressView("Loading research…").accessibilityIdentifier("research.status") }
            if let message = model.message {
                Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("research.status")
                Button("Retry Research") { model.refresh() }.disabled(model.loading).accessibilityIdentifier("research.retry")
            }
            if model.details != nil {
                Picker("Grader / grade", selection: Binding(get: { selectedGrade }, set: {
                    model.selectGrade(grader: $0.grader, grade: $0.grade)
                })) {
                    if !choices.contains(selectedGrade) {
                        Text(selectedGrade.grade.isEmpty ? "Choose grade" : selectedGrade.label + " • unavailable").tag(selectedGrade)
                    }
                    ForEach(choices) { choice in Text(choice.label).tag(choice) }
                }.pickerStyle(.menu).disabled(model.selectedVariant == nil).accessibilityIdentifier("research.grade")
                if let message = model.selectionMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("research.selectionStatus")
                }
                if model.selectedGrader == "RAW" {
                    Text("Raw research combines conditions.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.selectedGrader != "RAW", !model.loading {
                NavigationLink {
                    CustomPriceTagView(graded: GradedTagContext(research: model))
                } label: {
                    Label(model.selectedGrade?.preferredValuation == nil ? "Create a Manual Graded Tag" : "Create Graded Price Tag",
                          systemImage: "tag")
                }
                .accessibilityIdentifier("research.gradedTag")
                .accessibilityHint("Review sold listings or edit the price before printing. Inventory stays unchanged.")
            }
        }
        if let grade = model.selectedGrade {
            valuationDetails(grade)
            salesDetails(grade)
            if grade.dailyHistory?.series.isEmpty == false {
                ResearchEvidenceView(grade: grade)
            } else {
                Section("Daily history") {
                    Text("No daily history was returned for this grade.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("research.noDailyHistory")
                }
            }
        }
    }

    private func valuationDetails(_ grade: ResearchGrade) -> some View {
        Section("Valuation details") {
            if case .market(_)? = grade.preferredValuation, let guideValue = grade.guideValue {
                LabeledContent("Guide estimate", value: guideValue.money).accessibilityIdentifier("research.guideEstimate")
            }
            if let range = grade.valuationRange {
                LabeledContent("Valuation range", value: range.lowerBound.money + "–" + range.upperBound.money)
                    .accessibilityIdentifier("research.valuationRange")
            }
            if grade.grader != "RAW" {
                LabeledContent("Population at this grade", value: count(grade.population)).accessibilityIdentifier("research.population")
            }
            LabeledContent("Provider confidence", value: grade.confidence.map { "\($0) of 5" } ?? "Unavailable")
                .accessibilityIdentifier("research.confidence")
            if let syncedOn = grade.syncedOn {
                LabeledContent("Grade synced", value: syncedOn).accessibilityIdentifier("research.syncedOn")
            }
        }
    }

    @ViewBuilder private func salesDetails(_ grade: ResearchGrade) -> some View {
        let latest = grade.latestRecordedSale
        Section("Sales") {
            if let price = latest?.price {
                LabeledContent("Latest sale price", value: price.money).accessibilityIdentifier("research.latestSalePrice")
            }
            if let date = latest?.date {
                LabeledContent("Latest recorded sale", value: date).accessibilityIdentifier("research.lastSoldAt")
            }
            LabeledContent("Reported grade sales", value: count(grade.sales)).accessibilityIdentifier("research.gradeSales")
            if grade.sales == 0, latest != nil {
                Text("The provider lists a latest sale alongside a grade sales count of zero.")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("research.salesCountNote")
            }
        }

        let recent = grade.dailyHistory?.stats?.month
        Section("Past 30 days") {
            LabeledContent("Recorded sales", value: count(recent?.sales)).accessibilityIdentifier("research.sales30d")
            if let average = recent?.average {
                LabeledContent("Sold average", value: average.money).accessibilityIdentifier("research.average30d")
            }
            if recent?.low != nil || recent?.high != nil {
                DisclosureGroup("Sales price details") {
                    if let low = recent?.low { LabeledContent("Recorded low", value: low.money) }
                    if let high = recent?.high { LabeledContent("Recorded high", value: high.money) }
                }
            }
        }
    }

    private var selectedGrade: ResearchGradeChoice { .init(grader: model.selectedGrader, grade: model.selectedGradeLabel) }
    private var choices: [ResearchGradeChoice] {
        Array(Set(model.availableGrades.map { ResearchGradeChoice(grader: $0.grader, grade: $0.grade) })).sorted {
            $0.grader == $1.grader ? $0.grade.localizedStandardCompare($1.grade) == .orderedAscending : $0.grader < $1.grader
        }
    }
    private func count(_ value: Int?) -> String { value.map { $0.formatted() } ?? "Unavailable" }
}

private struct ResearchGradeChoice: Hashable, Identifiable {
    let grader: String
    let grade: String
    var id: Self { self }
    var label: String { grader == "RAW" && grade == "Raw" ? "Raw (ungraded)" : grader + " " + grade }
}
