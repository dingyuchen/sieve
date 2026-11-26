import SieveShared
import SwiftUI

struct FiltersView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingAdd = false
    @State private var regionsExpanded: Bool?

    var body: some View {
        NavigationStack {
            List {
                let listsByGroup = Dictionary(grouping: model.settings.lists, by: \.group)
                ForEach(FilterListGroup.allCases, id: \.self) { group in
                    if let lists = listsByGroup[group] {
                        listSection(group, lists: lists)
                    }
                }
            }
            .navigationTitle("Filters")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showingAdd = true } label: { Label("Add list", systemImage: "plus") }
                }
            }
            .safeAreaInset(edge: .bottom) { UpdateStatusBar() }
            .sheet(isPresented: $showingAdd) {
                AddFilterListView { list in
                    commit { $0.append(list) }
                }
            }
        }
    }

    private func listSection(_ group: FilterListGroup, lists: [FilterListConfig]) -> some View {
        let enabledCount = lists.filter(\.enabled).count
        let summary = "\(enabledCount) of \(lists.count) enabled"
        return Section {
            if group == .regions {
                DisclosureGroup(isExpanded: Binding(
                    get: { regionsExpanded ?? (enabledCount > 0) },
                    set: { regionsExpanded = $0 }
                )) {
                    listRows(lists)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.title)
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                listRows(lists)
            }
        } header: {
            if group != .regions {
                HStack {
                    Text(group.title)
                    Spacer()
                    Text(summary)
                }
            }
        } footer: {
            if group == .dns {
                Text("Lists with mostly cosmetic filters contribute few or no DNS domains. uBlock Origin Lite handles cosmetic filtering in Safari.")
            }
        }
    }

    private func listRows(_ lists: [FilterListConfig]) -> some View {
        ForEach(lists) { list in
            FilterListRow(
                list: binding(for: list),
                domainCount: model.build?.listDomainCounts[list.id],
                // Until the current URL downloads, the build still uses the last verified text,
                // so its record (including a failed fetch of the new URL) describes this list.
                download: model.downloads[list.id]
            )
            .deleteDisabled(!list.isCustom)
        }
        .onDelete { delete($0, from: lists) }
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

    private func delete(_ offsets: IndexSet, from lists: [FilterListConfig]) {
        let ids = offsets.map { lists[$0] }.filter(\.isCustom).map(\.id)
        guard !ids.isEmpty else { return }
        commit { $0.removeAll { ids.contains($0.id) } }
    }

    @discardableResult
    private func commit(_ edit: (inout [FilterListConfig]) -> Void) -> Bool {
        model.persist { edit(&$0.lists) }
    }
}

private struct FilterListRow: View {
    @Binding var list: FilterListConfig
    let domainCount: Int?
    let download: DownloadRecord?

    var body: some View {
        Toggle(isOn: $list.enabled) {
            VStack(alignment: .leading, spacing: 3) {
                Text(list.name)
                if let domainCount {
                    Text(domainCount == 0 ? "No DNS rules" : "\(domainCount.formatted()) DNS domains")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = download?.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if let date = download?.date {
                    Text("Updated \(date.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(list.url.host() ?? list.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier("filter-list-\(list.id)")
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if SieveApp.testsManualFilterUpdate, let date = download?.date {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityRepresentation {
                        Text("Last successful check")
                            .accessibilityValue(date.ISO8601Format(.init(includingFractionalSeconds: true)))
                            .accessibilityIdentifier("filter-list-check-\(list.id)")
                    }
            }
        }
        #endif
    }
}

private struct AddFilterListView: View {
    /// Returns whether the list was saved; the sheet stays open (keeping the entry) if not.
    let onAdd: (FilterListConfig) -> Bool
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var urlText = ""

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
                    Text("Use a hosts file, a plain domain list, or a list with DNS rules such as ||ads.example^.")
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
                        let title = name.trimmingCharacters(in: .whitespaces)
                        let list = FilterListConfig(id: "custom-\(UUID().uuidString.prefix(8))", name: title.isEmpty ? (url.host() ?? "Custom list") : title,
                                                    url: url, enabled: true, isCustom: true)
                        if onAdd(list) { dismiss() } else { saveFailed = true }
                    }
                    .disabled(url == nil)
                }
            }
        }
    }
}
