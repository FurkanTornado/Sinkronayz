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

    private var displayed: AudioEqualizerSettings { adjustment.preview ?? requested }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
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
                Spacer()
                Button("Flat (sıfırla)") {
                    adjustment.resetEqualizer(reset)
                }
                .accessibilityLabel("\(outputLabel), EQ Flat sıfırla")
                .accessibilityIdentifier("\(identifier)Flat")
                .help("EQ'yu açar ve üç bandı 0 dB yapar.")
            }

            band("Bass", key: \.bassDB, range: AudioEqualizerSettings.bassRange)
            band("Mid", key: \.midDB, range: AudioEqualizerSettings.midRange)
            band("Treble", key: \.trebleDB, range: AudioEqualizerSettings.trebleRange)

            Text(AudioEqualizerPresentation.appliedDescription(applied))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifier)Applied")
            Text("Kapalıyken bant ayarları saklanır; ses filtresiz geçer.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear { adjustment.cancel() }
    }

    private func band(_ label: String, key: WritableKeyPath<AudioEqualizerSettings, Double>,
                      range: ClosedRange<Double>) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(label)
                Spacer()
                Text("\(adjustment.preview == nil ? "İstenen" : "Önizleme"): \(AudioEqualizerPresentation.decibels(displayed[keyPath: key]))")
                    .monospacedDigit()
            }
            Slider(value: Binding(
                get: { displayed[keyPath: key] },
                set: { value in
                    adjustment.updateBand(key, value: value, requested: requested, commit: commit)
                }
            ), in: range, step: 1) {
                Text(label)
            } minimumValueLabel: {
                Text(AudioEqualizerPresentation.decibels(range.lowerBound))
            } maximumValueLabel: {
                Text(AudioEqualizerPresentation.decibels(range.upperBound))
            } onEditingChanged: {
                adjustment.editingChanged($0, commit: commit)
            }
            .accessibilityLabel("\(outputLabel), EQ \(label), desibel")
            .accessibilityValue(AudioEqualizerPresentation.decibels(displayed[keyPath: key]))
            .accessibilityIdentifier("\(identifier)\(label)Slider")
            .help("1 dB adım. Sürüklemeyi bıraktığınızda uygulanır; çalarken kısa bir ses kesintisi olur.")
        }
    }
}
