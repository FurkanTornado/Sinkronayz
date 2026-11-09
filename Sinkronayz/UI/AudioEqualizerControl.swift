import CoreAudio
import SwiftUI

typealias AudioEqualizerAdjustment = AudioControlAdjustment<AudioEqualizerSettings>

extension AudioControlAdjustment where Value == AudioEqualizerSettings {
    func updateBand(_ key: WritableKeyPath<AudioEqualizerSettings, Double>, value: Double,
                    requested: AudioEqualizerSettings, commit: @escaping @MainActor (AudioEqualizerSettings) -> Void) {
        var settings = preview ?? requested
        settings[keyPath: key] = value
        update(settings, commit: commit)
    }

    func setEnabled(_ enabled: Bool, requested: AudioEqualizerSettings,
                    commit: @MainActor (AudioEqualizerSettings) -> Void) {
        var settings = preview ?? requested
        settings.enabled = enabled
        cancel()
        commit(settings)
    }

    func resetEqualizer(_ reset: @MainActor () -> Void) {
        cancel()
        reset()
    }
}

// Presentation and transient editing only; requested/applied ownership stays in AudioEngine.
enum AudioEqualizerPresentation {
    static func decibels(_ value: Double) -> String {
        let magnitude = abs(value).formatted(.number.precision(.fractionLength(0)))
        return "\(value > 0 ? "+" : value < 0 ? "−" : "")\(magnitude) dB"
    }

    static func applied(_ snapshot: AppliedAudioEqualizers?, first: Bool,
                        selectedOutput: AudioDeviceID?) -> AudioEqualizerSettings? {
        guard let snapshot, let selectedOutput,
              (first ? snapshot.firstOutput : snapshot.secondOutput) == selectedOutput else { return nil }
        return first ? snapshot.requested.first : snapshot.requested.second
    }

    static func appliedDescription(_ settings: AudioEqualizerSettings?) -> String {
        guard let settings else { return "Uygulanan EQ: —" }
        guard settings.enabled else { return "Uygulanan EQ: Kapalı (bypass)" }
        return "Uygulanan EQ: Açık · Bass \(decibels(settings.bassDB)) · Mid \(decibels(settings.midDB)) · Treble \(decibels(settings.trebleDB))"
    }
}

struct AudioEqualizerControl: View {
    @ObservedObject var adjustment: AudioEqualizerAdjustment
    let requested: AudioEqualizerSettings
    let applied: AudioEqualizerSettings?
    let outputLabel: String
    let identifier: String
    let commit: @MainActor (AudioEqualizerSettings) -> Void
    let reset: @MainActor () -> Void
    @State private var activeBand: String?
    @State private var dragPosition: Double?

    private var displayed: AudioEqualizerSettings { adjustment.preview ?? requested }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Ekolayzer")
                    .font(.headline)
                Spacer()
                Toggle("EQ açık", isOn: Binding(
                    get: { displayed.enabled },
                    set: { enabled in
                        adjustment.setEnabled(enabled, requested: requested, commit: commit)
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("\(outputLabel), EQ açık")
                .accessibilityIdentifier("\(identifier)Enabled")
                Button("Flat") {
                    adjustment.resetEqualizer(reset)
                }
                .accessibilityLabel("\(outputLabel), EQ Flat sıfırla")
                .accessibilityIdentifier("\(identifier)Flat")
                .help("EQ'yu açar ve üç bandı 0 dB yapar.")
            }

            Text(adjustment.preview == nil ? "İstenen değerler" : "Önizleme")
                .font(.caption)
                .foregroundStyle(.secondary)

            band("Bass", key: \.bassDB, range: AudioEqualizerSettings.bassRange)
            band("Mid", key: \.midDB, range: AudioEqualizerSettings.midRange)
            band("Treble", key: \.trebleDB, range: AudioEqualizerSettings.trebleRange)

            Text(AudioEqualizerPresentation.appliedDescription(applied))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifier)Applied")
        }
        .onChange(of: adjustment.preview) { previous, current in
            if activeBand != nil && previous != nil && current == nil {
                activeBand = nil
                dragPosition = nil
            }
        }
        .onDisappear {
            activeBand = nil
            dragPosition = nil
            adjustment.cancel()
        }
    }

    private func band(_ label: String, key: WritableKeyPath<AudioEqualizerSettings, Double>,
                      range: ClosedRange<Double>) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .frame(width: 48, alignment: .leading)
            Slider(value: Binding(
                get: { activeBand == label ? (dragPosition ?? displayed[keyPath: key]) : displayed[keyPath: key] },
                set: { value in
                    if activeBand == label { dragPosition = value }
                    adjustment.updateBand(key, value: AudioSliderPosition.quantized(value, in: range),
                                          requested: requested, commit: commit)
                }
            ), in: range) {
                Text(label)
            } onEditingChanged: { editing in
                activeBand = editing ? label : nil
                dragPosition = editing ? displayed[keyPath: key] : nil
                adjustment.editingChanged(editing) { value in
                    if value != requested { commit(value) }
                }
            }
            .labelsHidden()
            .accessibilityLabel("\(outputLabel), EQ \(label), desibel")
            .accessibilityValue(AudioEqualizerPresentation.decibels(displayed[keyPath: key]))
            .accessibilityIdentifier("\(identifier)\(label)Slider")
            .help("1 dB adım; aralık \(AudioEqualizerPresentation.decibels(range.lowerBound)) ile \(AudioEqualizerPresentation.decibels(range.upperBound)). Sürüklemeyi bıraktığınızda uygulanır; çalarken kısa bir ses kesintisi olur.")
            Text(AudioEqualizerPresentation.decibels(displayed[keyPath: key]))
                .monospacedDigit()
                .frame(width: 55, alignment: .trailing)
        }
    }
}
