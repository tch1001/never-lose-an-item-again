import SwiftUI

@MainActor
struct CatalogDetailScreen: View {
  private enum Field: Hashable { case name, category }

  let api: CatalogAPI
  let itemID: String
  let onChange: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var detail: CatalogItemDetail?
  @State private var name = ""
  @State private var category = ""
  @State private var reviewed = false
  @State private var loadingRevision = 0
  @State private var mutationRevision = 0
  @State private var loadError: String?
  @State private var saveError: String?
  @State private var saving = false
  @State private var showsMerge = false
  @State private var didMerge = false
  @State private var evidence: CatalogSighting?
  @FocusState private var editing: Field?

  init(api: CatalogAPI, itemID: String, onChange: @escaping () -> Void) {
    self.api = api
    self.itemID = itemID
    self.onChange = onChange
  }

  var body: some View {
    Group {
      if let detail {
        ScrollView {
          VStack(alignment: .leading, spacing: 24) {
            if let loadError {
              CatalogInlineError(message: "Showing the saved item. \(loadError)") { loadingRevision += 1 }
            }
            CatalogArtwork(url: api.mediaURL(detail.item.thumbnailUrl), aspectRatio: 1.5)
              .clipShape(RoundedRectangle(cornerRadius: 20))
            editor(for: detail.item)
            if let latest = detail.sightings.first {
              latestEvidence(latest)
              if detail.sightings.count > 1 {
                sightingHistory(Array(detail.sightings.dropFirst()))
              }
            } else {
              Text("No sightings have been saved for this item.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Button {
              editing = nil
              showsMerge = true
            } label: {
              Label("Merge with another item", systemImage: "arrow.triangle.merge")
            }
            .buttonStyle(.bordered)
            .disabled(saving)
          }
          .frame(maxWidth: 640)
          .padding(16)
          .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
      } else if let loadError {
        ContentUnavailableView {
          Label("Item unavailable", systemImage: "exclamationmark.circle")
        } description: {
          Text(loadError)
        } actions: {
          Button("Try again") { loadingRevision += 1 }
            .buttonStyle(.borderedProminent)
        }
      } else {
        ProgressView("Loading item…")
      }
    }
    .navigationTitle(detail?.item.name ?? "Item")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: loadingRevision) { await load() }
    .sheet(item: $evidence) { sighting in
      CatalogEvidenceScreen(api: api, sighting: sighting)
    }
    .sheet(isPresented: $showsMerge, onDismiss: {
      if didMerge { dismiss() }
    }) {
      if let item = detail?.item {
        CatalogMergePicker(api: api, source: item) {
          mutationRevision += 1
          didMerge = true
          onChange()
          showsMerge = false
        }
      }
    }
  }

  private func editor(for item: CatalogItem) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 5) {
        Text("Name")
          .font(.subheadline.weight(.semibold))
        TextField("Name", text: $name, prompt: Text("Name this item"))
          .textFieldStyle(.roundedBorder)
          .font(.title3.weight(.semibold))
          .focused($editing, equals: .name)
      }

      VStack(alignment: .leading, spacing: 5) {
        Text("Category")
          .font(.subheadline.weight(.semibold))
        HStack {
          TextField("Category", text: $category)
            .textFieldStyle(.roundedBorder)
            .focused($editing, equals: .category)
          Menu {
            ForEach(CatalogAPI.suggestedCategories, id: \.self) { option in
              Button(option) { category = option }
            }
          } label: {
            Label("Suggested categories", systemImage: "list.bullet")
              .labelStyle(.iconOnly)
              .frame(minWidth: 44, minHeight: 44)
          }
        }
      }

      Toggle("Reviewed", isOn: $reviewed)
      if let saveError { CatalogInlineError(message: saveError) }
      Button {
        editing = nil
        save()
      } label: {
        HStack {
          if saving { ProgressView() }
          Text(saving ? "Saving…" : "Save item")
        }
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .disabled(saving || cleanedName.isEmpty || cleanedCategory.isEmpty ||
        (cleanedName == item.name && cleanedCategory == item.category && reviewed == item.reviewed))
    }
    .disabled(saving)
  }

  private func latestEvidence(_ sighting: CatalogSighting) -> some View {
    let contextURL = api.mediaURL(sighting.contextUrl)
    return VStack(alignment: .leading, spacing: 8) {
      Text("Latest sighting")
        .font(.title3.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Button {
        editing = nil
        evidence = sighting
      } label: {
        VStack(alignment: .leading, spacing: 10) {
          CatalogArtwork(url: contextURL ?? api.mediaURL(sighting.thumbnailUrl),
            aspectRatio: 16.0 / 10.0, isContext: contextURL != nil,
            boundingBox: contextURL == nil ? nil : sighting.normalizedBoundingBox)
            .clipShape(RoundedRectangle(cornerRadius: 14))
          HStack {
            CatalogSightingLabels(sighting: sighting)
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Opens sighting evidence")
    }
  }

  private func sightingHistory(_ sightings: [CatalogSighting]) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Earlier sightings")
        .font(.title3.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      LazyVStack(spacing: 0) {
        ForEach(sightings) { sighting in
          Button {
            editing = nil
            evidence = sighting
          } label: {
            HStack(spacing: 12) {
              CatalogArtwork(url: api.mediaURL(sighting.contextUrl ?? sighting.thumbnailUrl),
                aspectRatio: 1, isContext: sighting.contextUrl != nil)
                .frame(width: 62)
                .clipShape(RoundedRectangle(cornerRadius: 8))
              CatalogSightingLabels(sighting: sighting)
              Spacer()
              Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 8)
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens sighting evidence")
          if sighting.id != sightings.last?.id { Divider() }
        }
      }
    }
  }

  private var cleanedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var cleanedCategory: String { category.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func load() async {
    guard !saving, !didMerge else { return }
    let startingMutation = mutationRevision
    loadError = nil
    do {
      if detail == nil, let saved = await api.cachedDetail(for: itemID) {
        try Task.checkCancellation()
        guard startingMutation == mutationRevision else { return }
        detail = saved.value
        apply(saved.value.item)
      }
      let result = try await api.detail(for: itemID)
      try Task.checkCancellation()
      guard !saving, !didMerge, startingMutation == mutationRevision else { return }
      let hasEdits = detail.map {
        name != $0.item.name || category != $0.item.category || reviewed != $0.item.reviewed
      } ?? false
      detail = CatalogItemDetail(item: result.item, sightings: result.sightings.sorted {
        if $0.observedAt != $1.observedAt { return $0.observedAt > $1.observedAt }
        return $0.id < $1.id
      })
      if !hasEdits { apply(result.item) }
    } catch {
      guard !CatalogAPIError.wasCancelled(error), startingMutation == mutationRevision,
        !saving, !didMerge else { return }
      if case CatalogAPIError.server(status: 404, detail: _) = error {
        detail = nil
        onChange()
      }
      loadError = CatalogAPIError.message(for: error)
    }
  }

  private func save() {
    guard !saving, let current = detail?.item else { return }
    mutationRevision += 1
    saving = true
    saveError = nil
    let newName = cleanedName == current.name ? nil : cleanedName
    let newCategory = cleanedCategory == current.category ? nil : cleanedCategory
    let newReviewed = reviewed == current.reviewed ? nil : reviewed
    Task {
      defer { saving = false }
      do {
        let item = try await api.edit(itemID, name: newName, category: newCategory, reviewed: newReviewed)
        if let detail { self.detail = CatalogItemDetail(item: item, sightings: detail.sightings) }
        apply(item)
        onChange()
      } catch {
        saveError = CatalogAPIError.message(for: error)
      }
    }
  }

  private func apply(_ item: CatalogItem) {
    name = item.name
    category = item.category
    reviewed = item.reviewed
  }
}

@MainActor
private struct CatalogMergePicker: View {
  let api: CatalogAPI
  let source: CatalogItem
  let onMerge: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var search = ""
  @State private var options: [CatalogItem] = []
  @State private var hasLoaded = false
  @State private var error: String?
  @State private var mergeError: String?
  @State private var target: CatalogItem?
  @State private var confirmsMerge = false
  @State private var merging = false
  @State private var revision = 0

  init(api: CatalogAPI, source: CatalogItem, onMerge: @escaping () -> Void) {
    self.api = api
    self.source = source
    self.onMerge = onMerge
  }

  var body: some View {
    NavigationStack {
      List {
        if let mergeError { CatalogInlineError(message: mergeError) }
        if let error {
          CatalogInlineError(message: error) { revision += 1 }
        } else if !hasLoaded {
          ProgressView("Loading items…")
        } else if matches.isEmpty {
          Text(search.isEmpty ? "There are no other items to merge with." : "No matching items.")
            .foregroundStyle(.secondary)
        } else {
          Section("Choose the item to keep") {
            ForEach(matches) { item in
              Button {
                target = item
                confirmsMerge = true
              } label: {
                HStack(spacing: 12) {
                  CatalogArtwork(url: api.mediaURL(item.thumbnailUrl), aspectRatio: 1)
                    .frame(width: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                  VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).font(.headline)
                    Text(item.category).font(.subheadline).foregroundStyle(.secondary)
                    Text(item.isLastSeenEstimated
                      ? "Last seen \(item.lastSeen.formatted(.relative(presentation: .named))) (estimated)"
                      : "Last seen \(item.lastSeen.formatted(.relative(presentation: .named)))")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                  }
                  Spacer()
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
          }
        }
      }
      .searchable(text: $search, prompt: "Find an item to keep")
      .navigationTitle("Merge items")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
            .disabled(merging)
        }
      }
      .disabled(merging)
      .overlay {
        if merging {
          ProgressView("Merging items…")
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
      }
      .task(id: revision) { await load() }
      .confirmationDialog("Merge these items?", isPresented: $confirmsMerge, titleVisibility: .visible, presenting: target) { item in
        Button("Merge items", role: .destructive) { merge(into: item) }
        Button("Cancel", role: .cancel) {}
      } message: { item in
        Text("Keep “\(item.name)” and move all sightings from “\(source.name)” to it.")
      }
    }
    .interactiveDismissDisabled(merging)
  }

  private var matches: [CatalogItem] {
    let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return options }
    return options.filter { item in
      item.name.localizedStandardContains(term) || item.category.localizedStandardContains(term)
        || item.suggestedName.localizedStandardContains(term)
    }
  }

  private func load() async {
    error = nil
    do {
      let page = try await api.items()
      try Task.checkCancellation()
      options = page.items.filter { $0.id != source.id }
      hasLoaded = true
    } catch {
      if !CatalogAPIError.wasCancelled(error) { self.error = CatalogAPIError.message(for: error) }
    }
  }

  private func merge(into target: CatalogItem) {
    guard !merging else { return }
    merging = true
    mergeError = nil
    Task {
      defer { merging = false }
      do {
        _ = try await api.merge(source.id, into: target.id)
        onMerge()
      } catch {
        mergeError = CatalogAPIError.message(for: error)
      }
    }
  }
}
