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
                        ForEach($model.settings.lists.filter { $0.wrappedValue.target == group.target }) { $list in
                            FilterListRow(list: $list)
                                .onChange(of: list.enabled) { _, _ in
                                    hasPendingChanges = true
                                    model.save()
                                }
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
                    model.settings.lists.append(list)
                    model.save()
                    hasPendingChanges = true
                }
            }
        }
    }

    private func delete(_ offsets: IndexSet, in target: FilterListConfig.Target) {
        let visible = model.settings.lists.filter { $0.target == target }
        let ids = offsets.map { visible[$0] }.filter(\.isCustom).map(\.id)
        guard !ids.isEmpty else { return }
        model.settings.lists.removeAll { ids.contains($0.id) }
        model.save()
        hasPendingChanges = true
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
    let onAdd: (FilterListConfig) -> Void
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
            .navigationTitle("Add Filter List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard let url else { return }
                        let target: FilterListConfig.Target = BlockerShard(rawValue: targetKey).map { .contentBlocker($0) } ?? .dns
                        let title = name.trimmingCharacters(in: .whitespaces)
                        onAdd(FilterListConfig(id: "custom-\(UUID().uuidString.prefix(8))", name: title.isEmpty ? (url.host() ?? "Custom list") : title,
                                               url: url, target: target, enabled: true, isCustom: true))
                        dismiss()
                    }
                    .disabled(url == nil)
                }
            }
        }
    }
}
