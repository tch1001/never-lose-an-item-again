import MWDATCore
import SwiftUI

@main
struct GlassesVisionApp: App {
  private let setupError: String?

  init() {
    do {
      try Wearables.configure()
      setupError = nil
    } catch {
      setupError = error.localizedDescription
    }
  }

  var body: some Scene {
    WindowGroup {
      if let setupError {
        ContentUnavailableView("Setup failed", systemImage: "exclamationmark.triangle",
          description: Text(setupError))
      } else {
        GlassesWorkspaceView()
      }
    }
  }
}

@MainActor
private struct GlassesWorkspaceView: View {
  @StateObject private var workspace = CameraWorkspace()
  @AppStorage(CatalogAPI.serverPreference) private var catalogAddress = CatalogAPI.defaultServer
  @Environment(\.scenePhase) private var scenePhase
  @State private var selectedTab = ProcessInfo.processInfo.arguments.contains("--show-catalog") ? 1 : 0
  @State private var catalogPath: [CatalogItemRoute] = []
  @State private var photoItems = PipelinePhotoItems()

  var body: some View {
    @Bindable var model = workspace.camera
    TabView(selection: $selectedTab) {
      CameraPipelineScreen(model: model, pipeline: workspace.pipeline, photoItems: photoItems) { route in
        catalogPath = [route]
        selectedTab = 1
      }
        .tabItem { Label("Camera", systemImage: "camera") }
        .tag(0)
      CatalogScreen(path: $catalogPath) { serverBaseURL in
        photoItems.invalidate(serverBaseURL: serverBaseURL)
        Task { await workspace.pipeline.refresh(forceCompleted: true) }
      }
        .tabItem { Label("Catalog", systemImage: "square.grid.2x2") }
        .tag(1)
    }
    .tint(AppTheme.accent)
    .task {
      model.observe()
      await model.armForDiagnosticIfRequested()
    }
    .task(id: scenePhase) {
      guard scenePhase == .active else { return }
      await model.resumePhotoUploads()
    }
    .task(id: scenePhase) {
      guard scenePhase == .active else { return }
      var refreshCompleted = true
      while !Task.isCancelled {
        await workspace.pipeline.refresh(forceCompleted: refreshCompleted)
        refreshCompleted = false
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
      }
    }
    .onOpenURL { url in Task { await model.handleCallback(url) } }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { model.backgrounded() }
    }
    .alert("Allow glasses camera?", isPresented: $model.showCameraPermission) {
      Button("Continue to Meta AI") { Task { await model.allowCamera() } }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Approve camera access in Meta AI, then return here.")
    }
    .alert("Camera connection", isPresented: Binding(
      get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }
    )) {
      if let issue = model.connectionIssue, issue.message == model.errorMessage {
        ForEach(Array(issue.actions.prefix(2))) { action in
          Button(action.label) { Task { await model.recover(action) } }
        }
      }
      Button("Dismiss", role: .cancel) { model.errorMessage = nil }
    } message: {
      Text(model.errorMessage ?? "")
    }
    .task(id: catalogAddress) {
      guard let url = CatalogAPI.serverURL(from: catalogAddress) else { return }
      let api = CatalogAPI(baseURL: url)
      if let page = try? await api.items() {
        await CatalogImageStore.shared.prefetch(page.items.prefix(6).compactMap {
          CatalogImageStore.thumbnailURL(api.mediaURL($0.thumbnailUrl))
        })
      }
    }
  }
}

@MainActor
private final class CameraWorkspace: ObservableObject {
  let camera: CameraModel
  let pipeline: PhotoPipelineStore

  init() {
    let camera = CameraModel()
    self.camera = camera
    pipeline = PhotoPipelineStore(model: camera)
  }
}
