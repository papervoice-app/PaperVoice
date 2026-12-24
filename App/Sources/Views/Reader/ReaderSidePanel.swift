import SwiftUI

enum ReaderSidePanelTab: String, CaseIterable, Identifiable {
    case ask = "Ask"
    case notes = "Notes"

    var id: String { rawValue }
}

/// The panel beside the reader on iPad and Mac: Ask and Notes share one place, so the paper stays
/// readable while either is open. iPhone shows them as sheets instead.
struct ReaderSidePanel<Ask: View, Notes: View>: View {
    @Binding var tab: ReaderSidePanelTab
    let qaService: PaperQAService?
    let onClose: () -> Void
    @ViewBuilder let ask: Ask
    @ViewBuilder let notes: Notes

    @State private var confirmingClear = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                // Ask stays loaded behind Notes: removing it would cancel an answer being written.
                ask
                    .opacity(tab == .ask ? 1 : 0)
                    .disabled(tab != .ask)
                    .accessibilityHidden(tab != .ask)
                if tab == .notes {
                    notes
                        .background(Color(.systemBackground))
                }
            }
            .frame(maxHeight: .infinity)
        }
        .confirmationDialog("Clear this conversation?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { qaService?.clearConversation() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All questions and answers for this paper are removed.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Picker("Panel", selection: $tab) {
                ForEach(ReaderSidePanelTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if tab == .ask, qaService?.messages.isEmpty == false {
                Button("Clear Conversation", systemImage: "trash") { confirmingClear = true }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .hoverEffect(.highlight)
                    .help("Clear Conversation")
            }
            Button("Close Panel", systemImage: "xmark.circle.fill", action: onClose)
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(.secondary)
                .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
