import SwiftUI

struct CatalogItemRoute: Hashable {
  let itemID: String
  let serverBaseURL: URL
}

@MainActor
struct CatalogScreen: View {
  @Binding var path: [CatalogItemRoute]
  let onCatalogChange: (URL) -> Void
  @AppStorage(CatalogAPI.serverPreference) private var serverAddress = CatalogAPI.defaultServer
  @State private var showsSettings = false
  @State private var catalogRevision = 0

  var body: some View {
    NavigationStack(path: $path) {
      Group {
        if let url = CatalogAPI.serverURL(from: serverAddress) {
          CatalogBrowser(api: CatalogAPI(baseURL: url), showsSettings: showsSettings,
            catalogRevision: catalogRevision) { showsSettings = true }
            .id(url)
        } else {
          ContentUnavailableView {
            Label("Connect your catalog", systemImage: "server.rack")
          } description: {
            EmptyView()
          } actions: {
            Button("Server settings") { showsSettings = true }
              .buttonStyle(.borderedProminent)
          }
          .navigationTitle("Catalog")
        }
      }
      .navigationDestination(for: CatalogItemRoute.self) { route in
        CatalogDetailScreen(api: CatalogAPI(baseURL: route.serverBaseURL), itemID: route.itemID) {
          catalogRevision += 1
          onCatalogChange(route.serverBaseURL)
        }
      }
    }
    .sheet(isPresented: $showsSettings) {
      CatalogServerSettings(address: serverAddress) { serverAddress = $0 }
    }
  }
}

@MainActor
private struct CatalogServerSettings: View {
  @Environment(\.dismiss) private var dismiss
  @State private var address: String
  let save: (String) -> Void

  init(address: String, save: @escaping (String) -> Void) {
    _address = State(initialValue: address)
    self.save = save
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Server address", text: $address, prompt: Text("https://your-server"))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
        } header: {
          Text("Service address")
        } footer: {
          if isEmpty || validatedURL != nil {
            Text("Use an HTTPS address. For a private tailnet server, connect Tailscale.")
          } else {
            Text("Enter a server address with an optional port and no extra path.")
              .foregroundStyle(.red)
          }
        }
        Button("Use default server") { address = CatalogAPI.defaultServer }
      }
      .navigationTitle("Catalog server")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            save(validatedURL?.absoluteString ?? "")
            dismiss()
          }
          .disabled(!isEmpty && validatedURL == nil)
        }
      }
    }
  }

  private var isEmpty: Bool { address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  private var validatedURL: URL? { CatalogAPI.serverURL(from: address) }
}

@MainActor
private struct CatalogBrowser: View {
  private struct LoadKey: Equatable {
    let filter: CatalogFilter
    let revision: Int
    let catalogRevision: Int
    let isActive: Bool
  }

  let api: CatalogAPI
  let showsSettings: Bool
  let catalogRevision: Int
  let openSettings: () -> Void
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.scenePhase) private var scenePhase
  @ScaledMetric(relativeTo: .body) private var cardWidth: CGFloat = 136
  @State private var filter = CatalogFilter()
  @State private var loadedFilter: CatalogFilter?
  @State private var entries: [CatalogItem] = []
  @State private var categories: [String] = []
  @State private var requestID = UUID()
  @State private var loading = false
  @State private var isVisible = false
  @State private var revision = 0
  @State private var showsSources = false
  @State private var failure: String?
  @State private var failureFilter: CatalogFilter?

  init(api: CatalogAPI, showsSettings: Bool, catalogRevision: Int, openSettings: @escaping () -> Void) {
    self.api = api
    self.showsSettings = showsSettings
    self.catalogRevision = catalogRevision
    self.openSettings = openSettings
  }

  var body: some View {
    let loadKey = LoadKey(filter: filter, revision: revision, catalogRevision: catalogRevision,
      isActive: isVisible && scenePhase == .active && !showsSettings && !showsSources)
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        listing
      }
      .padding(.top, 8)
      .padding(.bottom, 24)
    }
    .background(.background)
    .navigationTitle("Catalog")
    .searchable(text: $filter.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search items")
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        filterMenu
        Menu {
          Button {
            showsSources = true
          } label: {
            Label("Footage", systemImage: "film.stack")
          }
          Button(action: openSettings) {
            Label("Server settings", systemImage: "server.rack")
          }
        } label: {
          Label("Catalog options", systemImage: "ellipsis")
            .labelStyle(.iconOnly)
        }
      }
    }
    .sheet(isPresented: $showsSources, onDismiss: { revision += 1 }) {
      CatalogSourcesScreen(api: api)
    }
    .onAppear { isVisible = true }
    .onDisappear { isVisible = false }
    .task(id: loadKey) {
      guard loadKey.isActive else { return }
      await monitor(loadKey.filter)
    }
    .refreshable { [filter] in await load(filter) }
  }

  private var hasActiveFilters: Bool { filter.category != nil || filter.needsReview }

  private var filterMenu: some View {
    Menu {
      Picker("Category", selection: $filter.category) {
        Text("All categories").tag(nil as String?)
        ForEach(categories, id: \.self) { category in
          Text(category).tag(Optional(category))
        }
      }
      .pickerStyle(.menu)
      Toggle("Needs review", isOn: $filter.needsReview)
      if hasActiveFilters {
        Divider()
        Button("Clear filters") {
          filter.category = nil
          filter.needsReview = false
        }
      }
    } label: {
      Label("Filters", systemImage: hasActiveFilters
        ? "line.3.horizontal.decrease.circle.fill"
        : "line.3.horizontal.decrease.circle")
        .labelStyle(.iconOnly)
    }
    .accessibilityValue(hasActiveFilters ? "Filters active" : "No filters")
  }

  @ViewBuilder private var listing: some View {
    let currentFailure = failureFilter == filter ? failure : nil
    if loadedFilter == filter, !entries.isEmpty {
      if let currentFailure {
        CatalogInlineError(message: currentFailure) { revision += 1 }
          .padding(.horizontal, 16)
      }
      let column = typeSize.isAccessibilitySize
        ? GridItem(.flexible(), alignment: .topLeading)
        : GridItem(.adaptive(minimum: min(cardWidth, 175)), spacing: 16, alignment: .topLeading)
      LazyVGrid(columns: [column], alignment: .leading, spacing: 24) {
        ForEach(entries) { item in
          NavigationLink(value: CatalogItemRoute(itemID: item.id, serverBaseURL: api.baseURL)) {
            CatalogCard(item: item, api: api)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 16)
    } else if let currentFailure {
      ContentUnavailableView {
        Label("Catalog unavailable", systemImage: "wifi.exclamationmark")
      } description: {
        Text(currentFailure)
          .font(.footnote)
      } actions: {
        Button("Retry") { revision += 1 }
          .buttonStyle(.borderedProminent)
        Button("Server settings", action: openSettings)
      }
    } else if loadedFilter == filter {
      if filter == CatalogFilter() {
        ContentUnavailableView {
          Label("No items yet", systemImage: "square.grid.2x2")
        } description: {
          EmptyView()
        } actions: {
          Button("Import footage") { showsSources = true }
            .buttonStyle(.borderedProminent)
        }
      } else {
        ContentUnavailableView {
          Label("No matching items", systemImage: "magnifyingglass")
        } description: {
          EmptyView()
        } actions: {
          Button("Clear search and filters") { filter = CatalogFilter() }
        }
      }
    } else {
      ProgressView("Loading catalog…")
        .frame(maxWidth: .infinity)
        .padding(36)
    }
  }

  private func monitor(_ snapshot: CatalogFilter) async {
    await load(snapshot, debounce: loadedFilter?.query != snapshot.query && !snapshot.query.isEmpty)
    while !Task.isCancelled {
      do {
        try await Task.sleep(for: .seconds(5))
      } catch {
        return
      }
      await load(snapshot, isPolling: true)
    }
  }

  private func load(_ snapshot: CatalogFilter, debounce: Bool = false, isPolling: Bool = false) async {
    guard snapshot == filter, !isPolling || !loading, !Task.isCancelled else { return }
    let id = UUID()
    requestID = id
    loading = true
    defer { if id == requestID { loading = false } }
    if !isPolling {
      failure = nil
      failureFilter = nil
    }
    do {
      if !isPolling, let saved = await api.cachedItems() {
        guard id == requestID, snapshot == filter, !Task.isCancelled else { return }
        apply(saved.value.matching(snapshot), filter: snapshot)
      }
      if debounce { try await Task.sleep(for: .milliseconds(250)) }
      let page = try await api.items()
      try Task.checkCancellation()
      guard id == requestID, snapshot == filter else { return }
      apply(page.matching(snapshot), filter: snapshot)
      failure = nil
      failureFilter = nil
    } catch {
      guard !CatalogAPIError.wasCancelled(error), id == requestID, snapshot == filter else { return }
      failure = CatalogAPIError.message(for: error)
      failureFilter = snapshot
    }
  }

  private func apply(_ page: CatalogPage, filter snapshot: CatalogFilter) {
    entries = page.items.sorted {
      if $0.lastSeen != $1.lastSeen { return $0.lastSeen > $1.lastSeen }
      return $0.id < $1.id
    }
    categories = page.categories.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    loadedFilter = snapshot
  }
}

private struct CatalogCard: View {
  let item: CatalogItem
  let api: CatalogAPI

  var body: some View {
    let lastSeen = item.lastSeen.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    VStack(alignment: .leading, spacing: 8) {
      CatalogArtwork(url: api.mediaURL(item.thumbnailUrl), aspectRatio: 1)
        .clipShape(RoundedRectangle(cornerRadius: 12))
      VStack(alignment: .leading, spacing: 3) {
        Text(item.name)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(2)
        Text(item.isLastSeenEstimated ? "Seen ≈ \(lastSeen)" : "Seen \(lastSeen)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .accessibilityLabel(item.isLastSeenEstimated ? "Estimated last seen \(lastSeen)" : "Last seen \(lastSeen)")
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
  }
}

@MainActor
struct CatalogArtwork: View {
  let url: URL?
  let aspectRatio: CGFloat
  var isContext = false
  var boundingBox: CGRect? = nil
  var loadsOriginal = false
  @State private var loadedImage: UIImage?
  @State private var loadedURL: URL?
  @State private var failed = false
  private var requestedURL: URL? { loadsOriginal ? url : CatalogImageStore.thumbnailURL(url) }

  private func availableImage(for url: URL) -> UIImage? {
    CatalogImageStore.shared.cached(url) ?? (loadedURL == url ? loadedImage : nil)
      ?? (loadsOriginal ? CatalogImageStore.thumbnailURL(url).flatMap { CatalogImageStore.shared.cached($0) } : nil)
  }

  var body: some View {
    Color(uiColor: .tertiarySystemFill)
      .aspectRatio(aspectRatio, contentMode: .fit)
      .overlay {
        if let url = requestedURL {
          if let image = availableImage(for: url) {
              Image(uiImage: image).resizable()
                .scaledToFit()
                .overlay {
                  if let boundingBox {
                    GeometryReader { geometry in
                      Rectangle()
                        .strokeBorder(Color.yellow, lineWidth: 2.5)
                        .shadow(color: .black.opacity(0.85), radius: 1.5)
                        .frame(width: boundingBox.width * geometry.size.width,
                          height: boundingBox.height * geometry.size.height)
                        .position(x: boundingBox.midX * geometry.size.width,
                          y: boundingBox.midY * geometry.size.height)
                    }
                    .allowsHitTesting(false)
                  }
                }
                .padding(isContext ? 0 : 8)
          } else if failed { placeholder }
          else { ProgressView() }
        } else {
          placeholder
        }
      }
      .clipped()
      .accessibilityHidden(true)
      .task(id: requestedURL) {
        loadedImage = nil
        failed = false
        guard let url = requestedURL else { return }
        do {
          let image = try await CatalogImageStore.shared.load(url)
          try Task.checkCancellation()
          loadedURL = url
          loadedImage = image
        } catch {
          if !Task.isCancelled { failed = true }
        }
      }
  }

  private var placeholder: some View {
    Image(systemName: isContext ? "photo" : "shippingbox")
      .font(.title2.weight(.light))
      .foregroundStyle(.secondary)
  }
}

struct CatalogInlineError: View {
  let message: String
  var retry: (() -> Void)? = nil
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let layout = typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    layout {
      Label(message, systemImage: "exclamationmark.circle")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let retry {
        Button("Retry", action: retry)
          .font(.subheadline)
          .fixedSize()
          .frame(minHeight: 44)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
