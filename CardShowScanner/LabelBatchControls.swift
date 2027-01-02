import SwiftUI

/// Counts refer to physical labels. A search changes visibility, never intent.
struct LabelBatchSelection: Equatable {
    let totalCopies: Int
    let visibleCopies: Int
    var hiddenCopies: Int { max(0, totalCopies - visibleCopies) }
    var canSubmit: Bool { totalCopies > 0 && hiddenCopies == 0 }

    init(drafts: [InventoryLabelDraft], visibleIDs: Set<UUID>, copies: (InventoryLabelDraft) -> Int) {
        var total = 0
        var visible = 0
        for draft in drafts {
            let count = copies(draft)
            total += count
            if visibleIDs.contains(draft.id) { visible += count }
        }
        totalCopies = total
        visibleCopies = visible
    }

    static func matches(_ card: CardCandidate, search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [card.name, card.set, card.number, card.identity.condition, card.identity.printing,
                card.identity.game, card.identity.language, InventoryLabelDraft.shortCondition(card.identity.condition)].joined(separator: " ")
            .localizedCaseInsensitiveContains(query)
    }
}

struct LabelSelectionControls: View {
    let totalCopies: Int
    let visibleCopies: Int
    let resultCount: Int
    let filtered: Bool
    let identifier: String
    let selectOnly: () -> Void
    let clear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if totalCopies > visibleCopies {
                let hidden = totalCopies - visibleCopies
                let warning = hidden == 1 ? "1 selected copy hidden" : "\(hidden.formatted()) selected copies hidden"
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(.orange)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(warning))
                    .accessibilityIdentifier(identifier + ".hiddenSelection")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { selectButton.fixedSize(); Spacer(); clearButton.fixedSize() }
                VStack(alignment: .leading) { selectButton; clearButton }
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.borderless)
    }

    private var selectButton: some View {
        Button(filtered ? "Select Only Results" : "Select All", action: selectOnly)
            .disabled(resultCount == 0)
            .accessibilityIdentifier(identifier + (identifier == "labels" ? ".selectAll" : ".selectResults"))
    }

    private var clearButton: some View {
        Button("Clear Selection", action: clear).disabled(totalCopies == 0)
            .accessibilityIdentifier(identifier + ".clearSelection")
    }
}

/// The same bottom bar is reachable while scrolling any source. Preview is
/// read-only. Saving writes a resumable batch without contacting the printer.
struct LabelBatchFooter: View {
    let identifier: String
    let count: Int
    let canPrepare: Bool
    let printerConnected: Bool
    let printerReady: Bool
    let preparing: Bool
    let preview: () -> Void
    let save: () -> Void
    let printNow: () -> Void
    var canPreview: Bool? = nil
    var saveChoicesOnly = false

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 10) {
                Text(count == 1 ? "1 label" : "\(count.formatted()) labels")
                    .monospacedDigit()
                    .accessibilityIdentifier(identifier + (identifier == "labels" ? ".totalCount" : ".count"))
                if preparing { ProgressView() }
                Spacer()
                Button(action: preview) { Label("Preview", systemImage: "magnifyingglass").frame(minHeight: 44) }
                    .accessibilityIdentifier(identifier + ".continueReview")
                    .disabled(preparing || !(canPreview ?? canPrepare))
            }.font(.subheadline.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { saveButton.fixedSize(); printButton.fixedSize() }
                VStack(spacing: 6) { saveButton; printButton }
            }.controlSize(.large)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .frame(maxWidth: .infinity).background(.bar)
    }

    private var saveButton: some View {
        Button(saveChoicesOnly ? "Save Choices" : "Save Batch", action: save)
            .buttonStyle(.bordered).disabled(!canPrepare || preparing)
            .accessibilityHint(saveChoicesOnly ? "Record checked stickers." : "Save for later without printing.")
            .accessibilityIdentifier(identifier + ".prepare")
    }

    @ViewBuilder private var printButton: some View {
        if !printerConnected && !saveChoicesOnly {
            ConnectLabelPrinterButton(identifier: identifier + ".connectPrinter")
                .disabled(preparing)
        } else if !saveChoicesOnly {
            Button(count == 1 ? "Print 1 Label" : "Print \(count.formatted()) Labels", action: printNow)
                .buttonStyle(.borderedProminent)
                .disabled(!canPrepare || !printerReady || preparing || count == 0)
                .accessibilityIdentifier(identifier + ".print")
        }
    }
}
