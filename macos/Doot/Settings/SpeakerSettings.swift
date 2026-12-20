import SwiftUI

/// The Speakers section: the model download, then the colour toggle. Shows one row set per
/// `SpeakerModelState`. Only these buttons use the network.
struct SpeakerSettings: View {
  @ObservedObject var model: AppModel
  @State private var confirmingRemove = false

  private var size: String { ByteCountFormatter.string(fromByteCount: model.speakerModels.totalBytes, countStyle: .file) }

  var body: some View {
    switch model.speakerModel {
    case .missing:
      Button("Download Speaker Model (\(size))", action: model.downloadSpeakerModel)
        .frame(minHeight: 44)
      note("Labels and colours finished captions for up to 8 speakers and marks overlapping speech. Doot downloads the 8-bit model once from Hugging Face. After that, it runs on this Mac.")
    case .downloading(let progress):
      ProgressView(value: progress.fraction ?? 0) { Text(progress.text).monospacedDigit() }
        .accessibilityLabel("Downloading the speaker model")
        .accessibilityValue(progress.fraction.map { "\(Int($0 * 100)) percent" } ?? "")
      Button("Cancel Download", action: model.cancelSpeakerModelDownload)
        .frame(minHeight: 44)
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.triangle")
        .foregroundStyle(DootStyle.warning)
        .textSelection(.enabled)
      Button("Try Again", action: model.downloadSpeakerModel)
        .frame(minHeight: 44)
    case .ready:
      Toggle("Label and colour captions by speaker", isOn: Binding(
        get: { model.preferences.speakerColours },
        set: { value in model.updatePreferences { $0.speakerColours = value } }))
        .frame(minHeight: 44)
      note("Runs on this Mac with all speech routes, including Apple on-device. Identifies up to 8 speakers and marks overlapping speech. Labels appear up to 3 seconds after a line finishes and can stay unknown on short or mixed audio. Applies to the next session.")
      Button("Remove Speaker Model…", role: .destructive) { confirmingRemove = true }
        .frame(minHeight: 44)
        .disabled(model.snapshot.phase.isRunning)
        .help(model.snapshot.phase.isRunning ? "Stop the capture, preview, or import first." : "Frees \(size).")
        .confirmationDialog("Remove the speaker model?", isPresented: $confirmingRemove) {
          Button("Remove Speaker Model", role: .destructive, action: model.removeSpeakerModel)
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("Speaker labels and colours stop until you download the model again (\(size)).")
        }
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }
}
