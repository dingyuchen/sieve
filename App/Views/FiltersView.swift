import FilterKit
import SieveShared
import SwiftUI

struct FiltersView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingAdd = false
    @State private var hasPendingChanges = false

    private var groups: [(title: String, footer: String, target: FilterListConfig.Target)] {
        BlockerShard.allCases.filter { $0 != .custom }.map {
            ($0.displayName, "Safari · \($0.displayName) blocker", FilterListConfig.Target.contentBlocker($0))
        } + [("DNS", "System-wide · used by DNS protection", .dns)]
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups, id: \.title) { group in
                    Section {
                        ForEach(model.settings.lists.filter { $0.target == group.target }) { list in
                            FilterListRow(list: binding(for: list))
                                .deleteDisabled(!list.isCustom)  // built-in lists can only be switched off
                        }
                        .onDelete { offsets in delete(offsets, in: group.target) }
                    } header: {
                        Text(group.title)
                    } footer: {
                        Text(group.footer)
                    }
                }
            }
            .navigationTitle("Filters")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showingAdd = true } label: { Label("Add list", systemImage: "plus") }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack {
                    if hasPendingChanges && !model.isUpdating {
                        Button {
                            hasPendingChanges = false
                            Task { await model.updateFilters(download: false) }
                        } label: {
                            Text("Apply changes").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                    }
                    UpdateStatusBar()
                }
            }
            .sheet(isPresented: $showingAdd) {
                AddFilterListView { list in
                    commit { $0.append(list) }
                }
            }
        }
    }

    /// Binds a row by list ID, not array position: positions shift when a list is deleted,
    /// and a stale index-based binding crashes when SwiftUI reads it during the update.
    private func binding(for list: FilterListConfig) -> Binding<FilterListConfig> {
        Binding(
            get: { model.settings.lists.first { $0.id == list.id } ?? list },
            set: { newValue in
                // The row only switches a list on or off; apply just that to the stored list.
                commit { lists in
                    guard let i = lists.firstIndex(where: { $0.id == list.id }) else { return }
                    lists[i].enabled = newValue.enabled
                }
            }
        )
    }

    private func delete(_ offsets: IndexSet, in target: FilterListConfig.Target) {
        let visible = model.settings.lists.filter { $0.target == target }
        let ids = offsets.map { visible[$0] }.filter(\.isCustom).map(\.id)
        guard !ids.isEmpty else { return }
        commit { $0.removeAll { ids.contains($0.id) } }
    }

    /// Applies a list edit to the stored lists only if it's saved (`persist` shows why not),
    /// so "Apply changes" only ever offers to convert what's stored.
    @discardableResult
    private func commit(_ edit: (inout [FilterListConfig]) -> Void) -> Bool {
        var changed = false
        let saved = model.persist { settings in
            let before = settings.lists
            edit(&settings.lists)
            changed = settings.lists != before
        }
        if saved, changed { hasPendingChanges = true }
        return saved
    }
}

private struct FilterListRow: View {
    @Binding var list: FilterListConfig

    var body: some View {
        Toggle(isOn: $list.enabled) {
            VStack(alignment: .leading, spacing: 3) {
                Text(list.name)
                if let error = list.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if let date = list.lastUpdated {
                    Text("Updated \(date.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(list.url.host() ?? list.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct AddFilterListView: View {
    /// Returns whether the list was saved; the sheet stays open (keeping the entry) if not.
    let onAdd: (FilterListConfig) -> Bool
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var urlText = ""
    @State private var targetKey = BlockerShard.general.rawValue

    private var url: URL? {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespaces)),
              url.scheme == "https" || url.scheme == "http", url.host() != nil else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("https://example.com/filters.txt", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Adblock Plus, uBlock Origin and AdGuard syntax are supported. DNS lists also accept hosts files and plain domain lists.")
                }
                Section("Use for") {
                    Picker("Target", selection: $targetKey) {
                        ForEach(BlockerShard.allCases.filter { $0 != .custom }, id: \.rawValue) {
                            Text("Safari · \($0.displayName)").tag($0.rawValue)
                        }
                        Text("DNS (all apps)").tag("dns")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            .alert("Couldn't save the list", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Sieve's settings couldn't be saved. Your entry is kept; try again in a moment.")
            }
            .navigationTitle("Add Filter List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard let url else { return }
                        let target: FilterListConfig.Target = BlockerShard(rawValue: targetKey).map { .contentBlocker($0) } ?? .dns
                        let title = name.trimmingCharacters(in: .whitespaces)
                        let list = FilterListConfig(id: "custom-\(UUID().uuidString.prefix(8))", name: title.isEmpty ? (url.host() ?? "Custom list") : title,
                                                    url: url, target: target, enabled: true, isCustom: true)
                        if onAdd(list) { dismiss() } else { saveFailed = true }
                    }
                    .disabled(url == nil)
                }
            }
        }
    }
}
