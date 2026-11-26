import SwiftUI

struct UserRulesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @State private var loaded = false
    @FocusState private var editing: Bool

    private static let examples = """
    ! Block a domain
    ||ads.example^
    ! Allow a domain
    @@||ok.example^
    ! Hosts file entry or plain domain
    0.0.0.0 tracker.example
    telemetry.example
    """

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $draft)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($editing)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(Self.examples)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.horizontal)
                Text("Enter one DNS rule per line. Use ||domain^, a hosts file entry, or a plain domain to block it. Use @@||domain^ to allow it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding()
            }
            .navigationTitle("My Rules")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        editing = false
                        let rules = draft
                        if !model.persist({ $0.userRules = rules }) {
                            editing = true
                        }
                    }
                    .disabled(draft == model.settings.userRules)
                }
            }
            .safeAreaInset(edge: .bottom) { UpdateStatusBar() }
            .onAppear {
                if !loaded { draft = model.settings.userRules; loaded = true }
            }
        }
    }
}
