import CoreAudio
import SwiftUI

enum AudioMaximumVolumePresentation {
    static let range: ClosedRange<Double> = 0...100

    static func percent(from maximum: Float) -> Int {
        Int((min(1, max(0, Double(maximum))) * 100).rounded())
    }

    static func scalar(from percent: Int) -> Float {
        Float(min(100, max(0, percent))) / 100
    }

    static func percentText(_ percent: Int) -> String { "%\(percent)" }

    static func zeroWarning(displayedPercent: Int, storedMaximum: Float) -> String? {
        guard displayedPercent == 0 else { return nil }
        return storedMaximum == 0
            ? "Maksimum %0 iken bu hoparlör duyulmaz."
            : "Maksimum %1’in altında; bu hoparlör çok kısık veya duyulmayabilir."
    }
}

// Maximum volume changes do not restart the audio engine, so valid updates commit immediately.
@MainActor
final class AudioMaximumVolumeAdjustment: ObservableObject {
    @Published private(set) var draft: String?
    @Published private(set) var hasInvalidInput = false

    static func parse(_ text: String) -> Int? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(text), (0...100).contains(value) else { return nil }
        return value
    }

    func beginTextEditing(current: Int) {
        guard draft == nil else { return }
        draft = String(min(100, max(0, current)))
        hasInvalidInput = false
    }

    func editText(_ text: String) {
        guard draft != nil else { return }
        draft = text
        hasInvalidInput = false
    }

    @discardableResult
    func finishTextEditing(commit: @MainActor (Int) -> Void, discardInvalid: Bool) -> Bool {
        guard let draft else { return true }
        guard let value = Self.parse(draft) else {
            hasInvalidInput = true
            if discardInvalid { self.draft = nil }
            return false
        }
        self.draft = nil
        hasInvalidInput = false
        commit(value)
        return true
    }

    func cancelTextEditing() {
        draft = nil
        hasInvalidInput = false
    }

    func useSlider(rawValue: Double, current: Int, commit: @MainActor (Int) -> Void) {
        if draft != nil { draft = nil }
        if hasInvalidInput { hasInvalidInput = false }
        let next = Int(AudioSliderPosition.quantized(rawValue, in: AudioMaximumVolumePresentation.range))
        if next != current { commit(next) }
    }

    func step(_ delta: Int, current: Int, commit: @MainActor (Int) -> Void) {
        let base: Int
        if let draft {
            guard let parsed = Self.parse(draft) else { hasInvalidInput = true; return }
            base = parsed
        } else {
            base = current
        }
        let next = base + delta
        guard (0...100).contains(next) else { return }
        if draft != nil { draft = String(next) }
        hasInvalidInput = false
        commit(next)
    }

    func cancel() {
        draft = nil
        hasInvalidInput = false
    }
}

struct AudioMaximumVolumeControl: View {
    @ObservedObject var adjustment: AudioMaximumVolumeAdjustment
    let uid: String
    let maximum: Float
    let currentMaximum: @MainActor () -> Float?
    let outputLabel: String
    let identifier: String
    let commit: @MainActor (Int) -> Void
    @FocusState private var fieldFocused: Bool
    @State private var dragPosition: Double?
    @State private var dragging = false

    private var displayedPercent: Int { AudioMaximumVolumePresentation.percent(from: maximum) }
    private var stepValue: Int? { adjustment.draft.map(AudioMaximumVolumeAdjustment.parse) ?? displayedPercent }
    private var latestPercent: Int { AudioMaximumVolumePresentation.percent(from: currentMaximum() ?? maximum) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Maksimum ses")
                    .font(.headline)
                Spacer()
                Text(adjustment.draft != nil ? "Düzenleme" : "Takip eden")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(identifier)Role")
                Button { adjustment.step(-1, current: latestPercent, commit: commit) } label: {
                    Image(systemName: "minus")
                }
                .disabled(stepValue == nil || stepValue == 0)
                .accessibilityLabel("\(outputLabel), maksimum sesi %1 azalt")
                .accessibilityIdentifier("\(identifier)Decrement")
                TextField("Maksimum ses (%)", text: Binding(
                    get: { adjustment.draft ?? String(displayedPercent) },
                    set: { adjustment.editText($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 50)
                .focused($fieldFocused)
                .background(DelayFocusDismissal(active: fieldFocused) {
                    _ = adjustment.finishTextEditing(commit: commit, discardInvalid: true)
                    fieldFocused = false
                })
                .accessibilityLabel("\(outputLabel), maksimum ses yüzdesi")
                .accessibilityIdentifier("\(identifier)Input")
                .onSubmit {
                    if adjustment.finishTextEditing(commit: commit, discardInvalid: false) { fieldFocused = false }
                }
                .onExitCommand {
                    adjustment.cancelTextEditing()
                    fieldFocused = false
                }
                .onMoveCommand { direction in
                    guard fieldFocused else { return }
                    if direction == .up { adjustment.step(1, current: latestPercent, commit: commit) }
                    if direction == .down { adjustment.step(-1, current: latestPercent, commit: commit) }
                }
                Text("%")
                Button { adjustment.step(1, current: latestPercent, commit: commit) } label: {
                    Image(systemName: "plus")
                }
                .disabled(stepValue == nil || stepValue == 100)
                .accessibilityLabel("\(outputLabel), maksimum sesi %1 artır")
                .accessibilityIdentifier("\(identifier)Increment")
            }

            Slider(value: Binding(
                get: { dragPosition ?? Double(displayedPercent) },
                set: { position in
                    if dragging { dragPosition = position }
                    adjustment.useSlider(rawValue: position, current: latestPercent, commit: commit)
                }
            ), in: AudioMaximumVolumePresentation.range) {
                Text("Maksimum ses (%)")
            } minimumValueLabel: {
                Text("0")
            } maximumValueLabel: {
                Text("100")
            } onEditingChanged: { editing in
                dragging = editing
                dragPosition = editing ? Double(latestPercent) : nil
            }
            .labelsHidden()
            .accessibilityLabel("\(outputLabel), maksimum ses, yüzde")
            .accessibilityValue(AudioMaximumVolumePresentation.percentText(displayedPercent))
            .accessibilityIdentifier("\(identifier)Slider")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjustment.step(1, current: latestPercent, commit: commit)
                case .decrement: adjustment.step(-1, current: latestPercent, commit: commit)
                @unknown default: return
                }
            }
            .help("Takip eden çıkışın ses aralığını %0–100 arasında ölçekler. Aygıt kimliğine göre saklanır ve kesintisiz uygulanır.")

            if adjustment.hasInvalidInput {
                Text("Geçersiz giriş: 0–100 arasında tam sayı girin.")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let zeroWarning = AudioMaximumVolumePresentation.zeroWarning(displayedPercent: displayedPercent, storedMaximum: maximum) {
                Text(zeroWarning)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier)ZeroWarning")
            }
        }
        .onChange(of: fieldFocused) { _, focused in
            if focused { adjustment.beginTextEditing(current: latestPercent) }
            else { _ = adjustment.finishTextEditing(commit: commit, discardInvalid: true) }
        }
        .onChange(of: uid) { _, _ in
            dragging = false
            dragPosition = nil
            fieldFocused = false
            adjustment.cancel()
        }
        .onDisappear {
            dragging = false
            dragPosition = nil
            adjustment.cancel()
        }
    }
}
