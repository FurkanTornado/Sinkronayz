import CoreAudio
import SwiftUI

struct ContentView: View {
    @ObservedObject var engine: AudioEngine
    @StateObject private var deviceCatalog = AudioOutputDeviceCatalog()
    @State private var selectedFirstOutputID: AudioDeviceID?
    @State private var selectedSecondOutputID: AudioDeviceID?
    @StateObject private var firstDelayAdjustment = AudioDelayAdjustment()
    @StateObject private var secondDelayAdjustment = AudioDelayAdjustment()
    @StateObject private var firstEqualizerAdjustment = AudioEqualizerAdjustment()
    @StateObject private var secondEqualizerAdjustment = AudioEqualizerAdjustment()
    @State private var controlError: String?

    private var hasTwoDistinctAvailableOutputs: Bool {
        AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: selectedFirstOutputID,
            second: selectedSecondOutputID,
            available: deviceCatalog.devices.map(\.id)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Çift ses çıkışı")
                            .font(.title2.weight(.semibold))
                        Text("Sistem sesini iki farklı fiziksel çıkışa gönderin; erken duyulan çıkışa gecikme ekleyin.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let error = deviceCatalog.errorDescription {
                        Label(
                            error,
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    } else if deviceCatalog.devices.isEmpty {
                        Label("Kullanılabilir fiziksel çıkış bulunamadı.", systemImage: "speaker.slash")
                            .foregroundStyle(.secondary)
                    }

                    outputControls("Birinci çıkış", identifier: "first", selection: $selectedFirstOutputID,
                                   otherOutput: selectedSecondOutputID, adjustment: firstDelayAdjustment,
                                   requested: engine.requestedDelays.firstMilliseconds,
                                   applied: engine.appliedDelays.flatMap {
                                       $0.firstOutput == selectedFirstOutputID ? $0.firstMilliseconds : nil
                                   }, commit: setFirstDelay,
                                   equalizerAdjustment: firstEqualizerAdjustment,
                                   requestedEQ: engine.requestedEqualizers.first,
                                   appliedEQ: AudioEqualizerPresentation.applied(engine.appliedEqualizers, first: true,
                                                                               selectedOutput: selectedFirstOutputID),
                                   commitEQ: setFirstEqualizer, resetEQ: resetFirstEqualizer)

                    outputControls("İkinci çıkış", identifier: "second", selection: $selectedSecondOutputID,
                                   otherOutput: selectedFirstOutputID, adjustment: secondDelayAdjustment,
                                   requested: engine.requestedDelays.secondMilliseconds,
                                   applied: engine.appliedDelays.flatMap {
                                       $0.secondOutput == selectedSecondOutputID ? $0.secondMilliseconds : nil
                                   }, commit: setSecondDelay,
                                   equalizerAdjustment: secondEqualizerAdjustment,
                                   requestedEQ: engine.requestedEqualizers.second,
                                   appliedEQ: AudioEqualizerPresentation.applied(engine.appliedEqualizers, first: false,
                                                                               selectedOutput: selectedSecondOutputID),
                                   commitEQ: setSecondEqualizer, resetEQ: resetSecondEqualizer)

                    Text("Gecikme ve EQ ayarları çıkış yuvalarında korunur; aygıt değişince o yuvada kalır. Çalarken aygıt değiştirmek için önce Durdur'a basın. Ayarlar kısa bir ses kesintisiyle uygulanır.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("Yüksek EQ artırımları ses bozulmasına (clipping) yol açabilir.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if deviceCatalog.devices.count < 2 && deviceCatalog.errorDescription == nil {
                        Text(deviceCatalog.devices.isEmpty
                             ? "Çift çıkış için iki fiziksel aygıt gerekir."
                             : "Çift çıkış için iki fiziksel aygıt gerekir; şu anda 1 kullanılabilir.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !hasTwoDistinctAvailableOutputs {
                        Label("İki farklı kullanılabilir aygıt seçin.", systemImage: "speaker.wave.2")
                            .foregroundStyle(.secondary)
                    }

                    if let listenerWarning = deviceCatalog.listenerWarning {
                        Text(listenerWarning)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 8) {
                    if engine.state == .starting || engine.state == .stopping {
                        ProgressView().controlSize(.small)
                    }
                    Text(engine.state.label)
                        .foregroundStyle(isEngineFailed ? Color.red : Color.primary)
                        .textSelection(.enabled)
                }
                .accessibilityIdentifier("audioEngineState")
                .fixedSize(horizontal: false, vertical: true)
                if let controlError {
                    Label(controlError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button("Başlat") {
                        guard let selectedFirstOutputID, let selectedSecondOutputID else { return }
                        firstDelayAdjustment.commit(setFirstDelay)
                        secondDelayAdjustment.commit(setSecondDelay)
                        commitEqualizerPreviews()
                        engine.start(firstOutput: selectedFirstOutputID, secondOutput: selectedSecondOutputID)
                    }
                    .disabled(!hasTwoDistinctAvailableOutputs || !engine.canStart)
                    .accessibilityIdentifier("startAudio")
                    Button("Durdur") {
                        engine.stop()
                        firstDelayAdjustment.commit(setFirstDelay)
                        secondDelayAdjustment.commit(setSecondDelay)
                        commitEqualizerPreviews()
                    }
                    .disabled(!engine.canStop)
                    .accessibilityIdentifier("stopAudio")
                    Spacer()
                    Button("Yenile", systemImage: "arrow.clockwise") {
                        deviceCatalog.refresh()
                    }
                    .keyboardShortcut("r", modifiers: [.command])
                }
            }
            .padding(24)
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 520, idealHeight: 670)
        .onChange(of: selectedFirstOutputID) { _, _ in
            firstDelayAdjustment.cancel()
            firstEqualizerAdjustment.cancel()
        }
        .onChange(of: selectedSecondOutputID) { _, _ in
            secondDelayAdjustment.cancel()
            secondEqualizerAdjustment.cancel()
        }
        .onChange(of: engine.state) { _, state in
            if case .failed = state { cancelEqualizerPreviews() }
        }
        .onChange(of: deviceCatalog.devices.map(\.id)) { _, availableDeviceIDs in
            let lostFirst = selectedFirstOutputID.map { !availableDeviceIDs.contains($0) } ?? false
            let lostSecond = selectedSecondOutputID.map { !availableDeviceIDs.contains($0) } ?? false
            if lostFirst || lostSecond {
                cancelEqualizerPreviews()
                engine.selectedOutputBecameUnavailable()
            }
            if lostFirst { selectedFirstOutputID = nil }
            if lostSecond { selectedSecondOutputID = nil }
        }
    }

    private var isEngineFailed: Bool {
        if case .failed = engine.state { return true }
        return false
    }

    private func outputControls(_ title: String, identifier: String, selection: Binding<AudioDeviceID?>,
                                otherOutput: AudioDeviceID?, adjustment: AudioDelayAdjustment,
                                requested: Double, applied: Double?, commit: @escaping @MainActor (Double) -> Void,
                                equalizerAdjustment: AudioEqualizerAdjustment, requestedEQ: AudioEqualizerSettings,
                                appliedEQ: AudioEqualizerSettings?,
                                commitEQ: @escaping @MainActor (AudioEqualizerSettings) -> Void,
                                resetEQ: @escaping @MainActor () -> Void) -> some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 14) {
                Picker("Aygıt", selection: selection) {
                    Text("Aygıt seçin").tag(nil as AudioDeviceID?)
                    ForEach(deviceCatalog.devices) { device in
                        Text(device.name)
                            .tag(Optional(device.id))
                            .disabled(device.id == otherOutput)
                    }
                }
                .accessibilityLabel("\(title), aygıt")
                .accessibilityIdentifier("\(identifier)AudioOutputPicker")
                .disabled(!engine.canChangeSelection || deviceCatalog.devices.isEmpty)

                AudioDelayControl(adjustment: adjustment, requested: requested, applied: applied,
                                  outputLabel: title, identifier: "\(identifier)AudioDelaySlider", commit: commit)
                    .disabled(!deviceCatalog.devices.contains { $0.id == selection.wrappedValue })

                Divider()
                AudioEqualizerControl(adjustment: equalizerAdjustment, requested: requestedEQ, applied: appliedEQ,
                                      outputLabel: title, identifier: "\(identifier)AudioEQ", commit: commitEQ, reset: resetEQ)
                    .disabled(!deviceCatalog.devices.contains { $0.id == selection.wrappedValue } || isEngineFailed)
            }
            .padding(8)
        }
    }

    private func setFirstDelay(_ value: Double) {
        updateControl { try engine.setFirstDelay(milliseconds: value) }
    }

    private func setSecondDelay(_ value: Double) {
        updateControl { try engine.setSecondDelay(milliseconds: value) }
    }

    private func setFirstEqualizer(_ settings: AudioEqualizerSettings) {
        updateControl { try engine.setFirstEqualizer(settings) }
    }

    private func setSecondEqualizer(_ settings: AudioEqualizerSettings) {
        updateControl { try engine.setSecondEqualizer(settings) }
    }

    private func resetFirstEqualizer() {
        updateControl { try engine.resetFirstEqualizer() }
    }

    private func resetSecondEqualizer() {
        updateControl { try engine.resetSecondEqualizer() }
    }

    private func commitEqualizerPreviews() {
        firstEqualizerAdjustment.commit(setFirstEqualizer)
        secondEqualizerAdjustment.commit(setSecondEqualizer)
        cancelEqualizerPreviews()
    }

    private func cancelEqualizerPreviews() {
        firstEqualizerAdjustment.cancel()
        secondEqualizerAdjustment.cancel()
    }

    private func updateControl(_ update: () throws -> Void) {
        do {
            try update()
            controlError = nil
        } catch {
            controlError = error.localizedDescription
        }
    }
}
