import FilterKit
import SieveShared
import SwiftUI

struct AllowlistView: View {
    @EnvironmentObject private var model: AppModel
    @State private var newDomain = ""

    private var normalized: String { SieveSettings.allowlistDomain(for: newDomain) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("example.com", text: $newDomain)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit(add)
                        Button("Add", action: add)
                            .disabled(!Domain.isValidHostname(normalized))
                    }
                } footer: {
                    Text("Sieve does not block anything on these sites or their subdomains, in Safari or over DNS. You can also toggle a site from the Sieve Advanced button in Safari's toolbar.")
                }
                if !model.settings.allowlist.isEmpty {
                    Section("Allowed sites") {
                        ForEach(model.settings.allowlist, id: \.self) { Text($0) }
                            .onDelete(perform: model.removeFromAllowlist)
                    }
                }
            }
            .navigationTitle("Allowlist")
            .safeAreaInset(edge: .bottom) { UpdateStatusBar() }
        }
    }

    private func add() {
        guard Domain.isValidHostname(normalized) else { return }
        // Keep what was typed if it couldn't be saved (the error is shown).
        if model.addToAllowlist(normalized) { newDomain = "" }
    }
}
