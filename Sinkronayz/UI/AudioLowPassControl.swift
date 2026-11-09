import CoreAudio
import SwiftUI

typealias AudioLowPassAdjustment = AudioControlAdjustment<AudioLowPassSettings>

extension AudioControlAdjustment where Value == AudioLowPassSettings {
    func updateCutoff(_ value: Double, requested: AudioLowPassSettings,
                      commit: @escaping @MainActor (AudioLowPassSettings) -> Void) {
        var settings = preview ?? requested
        settings.cutoffHz = value
        guard settings != (preview ?? requested) else { return }
        update(settings) { value in
            if value != requested { commit(value) }
        }
    }

    func setEnabled(_ enabled: Bool, requested: AudioLowPassSettings,
                    commit: @MainActor (AudioLowPassSettings) -> Void) {
        var settings = preview ?? requested
        settings.enabled = enabled
        cancel()
        if settings != requested { commit(settings) }
    }
}

enum AudioLowPassPresentation {
    static let range = Double(PCMLowPassMinimumCutoffHz)...Double(PCMLowPassMaximumCutoffHz)
    static let step = Double(PCMLowPassCutoffStepHz)

    // Only native slider positions enter here; engine requests still validate independently.
    static func quantized(_ value: Double) -> Double {
        let position = ((value - range.lowerBound) / step).rounded() * step + range.lowerBound
        return min(range.upperBound, max(range.lowerBound, position))
    }

    static func frequency(_ value: Double) -> String { "\(Int(value)) Hz" }

    static func applied(_ snapshot: AppliedAudioLowPassFilters?, first: Bool,
                        selectedOutput: AudioDeviceID?) -> AudioLowPassSettings? {
        guard let snapshot, let selectedOutput,
              (first ? snapshot.firstOutput : snapshot.secondOutput) == selectedOutput else { return nil }
        return first ? snapshot.requested.first : snapshot.requested.second
    }

    static func appliedDescription(_ settings: AudioLowPassSettings?) -> String {
        guard let settings else { return "Uygulanan Low-Pass: —" }
        return settings.enabled ? "Uygulanan Low-Pass: Açık · \(frequency(settings.cutoffHz))"
            : "Uygulanan Low-Pass: Kapalı (bypass)"
    }
}

struct AudioLowPassControl: View {
    @ObservedObject var adjustment: AudioLowPassAdjustment
    let requested: AudioLowPassSettings
    let applied: AudioLowPassSettings?
    let outputLabel: String
    let identifier: String
    let commit: @MainActor (AudioLowPassSettings) -> Void
    @State private var isDragging = false
    @State private var dragPosition: Double?

    private var displayed: AudioLowPassSettings { adjustment.preview ?? requested }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Low-Pass", isOn: Binding(
                get: { displayed.enabled },
                set: { adjustment.setEnabled($0, requested: requested, commit: commit) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("\(outputLabel), Low-Pass")
            .accessibilityIdentifier("\(identifier)Enabled")

            HStack(spacing: 10) {
                Text("Kesim")
                    .frame(width: 48, alignment: .leading)
                Slider(value: Binding(
                    get: { isDragging ? (dragPosition ?? displayed.cutoffHz) : displayed.cutoffHz },
                    set: { value in
                        if isDragging { dragPosition = value }
                        adjustment.updateCutoff(AudioLowPassPresentation.quantized(value), requested: requested, commit: commit)
                    }
                ), in: AudioLowPassPresentation.range) {
                    Text("Kesim frekansı")
                } onEditingChanged: { editing in
                    isDragging = editing
                    dragPosition = editing ? displayed.cutoffHz : nil
                    adjustment.editingChanged(editing) { value in
                        if value != requested { commit(value) }
                    }
                }
                .labelsHidden()
                .accessibilityLabel("\(outputLabel), Low-Pass kesim frekansı")
                .accessibilityValue(AudioLowPassPresentation.frequency(displayed.cutoffHz))
                .accessibilityIdentifier("\(identifier)CutoffSlider")
                .accessibilityAdjustableAction { direction in
                    let delta: Double
                    switch direction {
                    case .increment: delta = AudioLowPassPresentation.step
                    case .decrement: delta = -AudioLowPassPresentation.step
                    @unknown default: return
                    }
                    let next = displayed.cutoffHz + delta
                    guard AudioLowPassPresentation.range.contains(next) else { return }
                    adjustment.updateCutoff(next, requested: requested, commit: commit)
                }
                .help("60–400 Hz, 5 Hz adım. Sürüklemeyi bıraktığınızda uygulanır; kapalıyken değer saklanır.")
                Text(AudioLowPassPresentation.frequency(displayed.cutoffHz))
                    .monospacedDigit()
                    .frame(width: 55, alignment: .trailing)
            }
            Text(adjustment.preview == nil ? (displayed.enabled ? "İstenen" : "İstenen · kapalıyken saklanır") : "Önizleme")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(AudioLowPassPresentation.appliedDescription(applied))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifier)Applied")
        }
        .onChange(of: adjustment.preview) { previous, current in
            if isDragging && previous != nil && current == nil {
                isDragging = false
                dragPosition = nil
            }
        }
        .onDisappear {
            isDragging = false
            dragPosition = nil
            adjustment.cancel()
        }
    }
}
