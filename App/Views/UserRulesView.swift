import SwiftUI

struct UserRulesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var draft = ""
    @State private var loaded = false
    @FocusState private var editing: Bool

    private static let examples = """
    ! Block a domain everywhere (Safari + DNS)
    ||ads.example.com^
    ! Hide an element on one site
    example.com##.sponsored-banner
    ! Unblock something a list breaks
    @@||cdn.example.com/player.js
    ! Scriptlet (needs Sieve Advanced)
    example.com##+js(set-constant, adsEnabled, false)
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
                Text("Your rules go into the Custom Rules blocker. Your exceptions (@@) apply to every blocker. JavaScript rules (#%#) are allowed here because you wrote them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding()
            }
            .navigationTitle("My Rules")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        editing = false
                        // Only convert what was actually saved; otherwise keep it as a draft.
                        let rules = draft
                        if model.persist({ $0.userRules = rules }) {
                            Task { await model.updateFilters(download: false) }
                        } else {
                            editing = true
                        }
                    }
                    .disabled(draft == model.settings.userRules || model.isUpdating)
                }
            }
            .safeAreaInset(edge: .bottom) { UpdateStatusBar() }
            .onAppear {
                if !loaded { draft = model.settings.userRules; loaded = true }
            }
        }
    }
}
