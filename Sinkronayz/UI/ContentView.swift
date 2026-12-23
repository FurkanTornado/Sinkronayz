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
    @StateObject private var firstLowPassAdjustment = AudioLowPassAdjustment()
    @StateObject private var secondLowPassAdjustment = AudioLowPassAdjustment()
    @StateObject private var firstMaxVolumeAdjustment = AudioMaximumVolumeAdjustment()
    @StateObject private var secondMaxVolumeAdjustment = AudioMaximumVolumeAdjustment()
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
                VStack(alignment: .leading, spacing: 12) {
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
                                   currentRequested: { engine.requestedDelays.firstMilliseconds },
                                   applied: engine.appliedDelays.flatMap {
                                       $0.firstOutput == selectedFirstOutputID ? $0.firstMilliseconds : nil
                                   }, commit: setFirstDelay,
                                   equalizerAdjustment: firstEqualizerAdjustment,
                                   requestedEQ: engine.requestedEqualizers.first,
                                   appliedEQ: AudioEqualizerPresentation.applied(engine.appliedEqualizers, first: true,
                                                                               selectedOutput: selectedFirstOutputID),
                                   commitEQ: setFirstEqualizer, resetEQ: resetFirstEqualizer,
                                   lowPassAdjustment: firstLowPassAdjustment, requestedLowPass: engine.requestedLowPassFilters.first,
                                   appliedLowPass: AudioLowPassPresentation.applied(engine.appliedLowPassFilters, first: true, selectedOutput: selectedFirstOutputID),
                                   commitLowPass: setFirstLowPass,
                                   maxVolumeAdjustment: firstMaxVolumeAdjustment)

                    outputControls("İkinci çıkış", identifier: "second", selection: $selectedSecondOutputID,
                                   otherOutput: selectedFirstOutputID, adjustment: secondDelayAdjustment,
                                   requested: engine.requestedDelays.secondMilliseconds,
                                   currentRequested: { engine.requestedDelays.secondMilliseconds },
                                   applied: engine.appliedDelays.flatMap {
                                       $0.secondOutput == selectedSecondOutputID ? $0.secondMilliseconds : nil
                                   }, commit: setSecondDelay,
                                   equalizerAdjustment: secondEqualizerAdjustment,
                                   requestedEQ: engine.requestedEqualizers.second,
                                   appliedEQ: AudioEqualizerPresentation.applied(engine.appliedEqualizers, first: false,
                                                                               selectedOutput: selectedSecondOutputID),
                                   commitEQ: setSecondEqualizer, resetEQ: resetSecondEqualizer,
                                   lowPassAdjustment: secondLowPassAdjustment, requestedLowPass: engine.requestedLowPassFilters.second,
                                   appliedLowPass: AudioLowPassPresentation.applied(engine.appliedLowPassFilters, first: false, selectedOutput: selectedSecondOutputID),
                                   commitLowPass: setSecondLowPass,
                                   maxVolumeAdjustment: secondMaxVolumeAdjustment)

                    Text("Gecikme, EQ ve Low-Pass ayarları çıkış yuvasında korunur ve çalarken kısa bir ses kesintisiyle uygulanır. Çalarken aygıt değiştirmek için önce durdurun. Maksimum ses aygıta göre saklanır ve kesintisiz uygulanır.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("EQ kapalıyken bant ayarları korunur. Yüksek artırımlar ses bozulmasına (clipping) yol açabilir.")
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
                .padding(16)
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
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
                if let volumeFollowStatus = engine.volumeFollowStatus {
                    Label(volumeFollowStatus, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("volumeFollowStatus")
                }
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
                        commitLowPassPreviews()
                        engine.start(firstOutput: selectedFirstOutputID, secondOutput: selectedSecondOutputID)
                    }
                    .disabled(!hasTwoDistinctAvailableOutputs || !engine.canStart)
                    .accessibilityIdentifier("startAudio")
                    Button("Durdur") {
                        engine.stop()
                        firstDelayAdjustment.commit(setFirstDelay)
                        secondDelayAdjustment.commit(setSecondDelay)
                        commitEqualizerPreviews()
                        commitLowPassPreviews()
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
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 480, idealWidth: 660, maxWidth: 680,
               minHeight: 520, idealHeight: 810, maxHeight: 840)
        .onChange(of: selectedFirstOutputID) { _, _ in
            firstDelayAdjustment.cancel()
            firstEqualizerAdjustment.cancel()
            firstLowPassAdjustment.cancel()
            firstMaxVolumeAdjustment.cancel()
        }
        .onChange(of: selectedSecondOutputID) { _, _ in
            secondDelayAdjustment.cancel()
            secondEqualizerAdjustment.cancel()
            secondLowPassAdjustment.cancel()
            secondMaxVolumeAdjustment.cancel()
        }
        .onChange(of: engine.state) { _, state in
            if case .failed = state {
                cancelEqualizerPreviews()
                cancelLowPassPreviews()
                firstMaxVolumeAdjustment.cancel()
                secondMaxVolumeAdjustment.cancel()
            }
        }
        .onChange(of: deviceCatalog.devices.map(\.id)) { _, availableDeviceIDs in
            let lostFirst = selectedFirstOutputID.map { !availableDeviceIDs.contains($0) } ?? false
            let lostSecond = selectedSecondOutputID.map { !availableDeviceIDs.contains($0) } ?? false
            if lostFirst || lostSecond {
                cancelEqualizerPreviews()
                cancelLowPassPreviews()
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
                                requested: Double, currentRequested: @escaping @MainActor () -> Double,
                                applied: Double?, commit: @escaping @MainActor (Double) -> Void,
                                equalizerAdjustment: AudioEqualizerAdjustment, requestedEQ: AudioEqualizerSettings,
                                appliedEQ: AudioEqualizerSettings?,
                                commitEQ: @escaping @MainActor (AudioEqualizerSettings) -> Void,
                                resetEQ: @escaping @MainActor () -> Void,
                                lowPassAdjustment: AudioLowPassAdjustment, requestedLowPass: AudioLowPassSettings,
                                appliedLowPass: AudioLowPassSettings?,
                                commitLowPass: @escaping @MainActor (AudioLowPassSettings) -> Void,
                                maxVolumeAdjustment: AudioMaximumVolumeAdjustment) -> some View {
        let isSelectedAvailable = deviceCatalog.devices.contains { $0.id == selection.wrappedValue }
        return GroupBox(title) {
            VStack(alignment: .leading, spacing: 10) {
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

                if let selectedID = selection.wrappedValue, isSelectedAvailable {
                    volumeRoleSection(title: title, identifier: identifier, selectedID: selectedID,
                                      adjustment: maxVolumeAdjustment)
                }

                AudioDelayControl(adjustment: adjustment, requested: requested, currentRequested: currentRequested, applied: applied,
                                  outputLabel: title, identifier: "\(identifier)AudioDelaySlider", commit: commit)
                    .disabled(!isSelectedAvailable)

                Divider()
                AudioEqualizerControl(adjustment: equalizerAdjustment, requested: requestedEQ, applied: appliedEQ,
                                      outputLabel: title, identifier: "\(identifier)AudioEQ", commit: commitEQ, reset: resetEQ)
                    .disabled(!isSelectedAvailable || isEngineFailed)

                Divider()
                AudioLowPassControl(adjustment: lowPassAdjustment, requested: requestedLowPass, applied: appliedLowPass,
                                    outputLabel: title, identifier: "\(identifier)AudioLowPass", commit: commitLowPass)
                    .disabled(!isSelectedAvailable || isEngineFailed)
            }
            .padding(4)
        }
    }

    @ViewBuilder
    private func volumeRoleSection(title: String, identifier: String, selectedID: AudioDeviceID,
                                   adjustment: AudioMaximumVolumeAdjustment) -> some View {
        let volumeState = engine.volumeFollowState
        if volumeState.leaderID == selectedID {
            Divider()
            Label("Ana çıkış — Mac ses tuşlarıyla yönetilir.", systemImage: "speaker.wave.2")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("\(identifier)AudioVolumeRole")
        } else if volumeState.followerID == selectedID {
            Divider()
            if let uid = volumeState.followerUID, let maximum = volumeState.followerMaximum {
                AudioMaximumVolumeControl(
                    adjustment: adjustment,
                    uid: uid,
                    maximum: maximum,
                    currentMaximum: {
                        let current = engine.volumeFollowState
                        guard current.followerID == selectedID, current.followerUID == uid else { return nil }
                        return current.followerMaximum
                    },
                    outputLabel: title,
                    identifier: "\(identifier)AudioMaxVolume",
                    commit: { percent in
                        engine.setFollowerMaximum(AudioMaximumVolumePresentation.scalar(from: percent), for: uid)
                    }
                )
                .disabled(isEngineFailed)
            } else {
                Label("Takip eden çıkış — maksimum ses henüz okunamadı.", systemImage: "speaker.wave.1")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier)AudioVolumeRole")
            }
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

    private func setFirstLowPass(_ settings: AudioLowPassSettings) {
        updateControl { try engine.setFirstLowPass(settings) }
    }

    private func setSecondLowPass(_ settings: AudioLowPassSettings) {
        updateControl { try engine.setSecondLowPass(settings) }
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

    private func commitLowPassPreviews() {
        firstLowPassAdjustment.commit(setFirstLowPass)
        secondLowPassAdjustment.commit(setSecondLowPass)
        cancelLowPassPreviews()
    }

    private func cancelLowPassPreviews() {
        firstLowPassAdjustment.cancel()
        secondLowPassAdjustment.cancel()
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
