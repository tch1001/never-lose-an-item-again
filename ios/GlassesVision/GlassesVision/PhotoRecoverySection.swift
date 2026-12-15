import SwiftUI

struct PhotoRecoverySection: View {
  let model: CameraModel

  private var files: [URL] {
    let previews = model.pendingPhotoRequests.filter { $0.hiddenFromTimeline == true }.compactMap(\.previewURL)
    return Array(Set(previews + model.unmatchedPhotoURLs)).sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  var body: some View {
    if !files.isEmpty {
      DisclosureGroup("Unmatched images (\(files.count))") {
        VStack(alignment: .leading, spacing: 16) {
          Text("These images are kept on this iPhone, but cannot be safely matched to a button press. They are not extra captures in your photo feed.")
            .font(.footnote)
            .foregroundStyle(.secondary)
          ForEach(files, id: \.self) { url in
            HStack(spacing: 16) {
              LocalPipelinePhoto(url: url, maxPixelSize: 360, contentMode: .fit)
                .frame(width: 120, height: 120)
              ShareLink("Save or share image", item: url)
            }
          }
        }
        .padding(.vertical)
      }
    }
  }
}
