import SwiftUI

// Only an uncommitted UI preview lives here. AudioEngine remains the source of
// truth for requested/applied settings and owns all restart serialization.
@MainActor
final class AudioControlAdjustment<Value: Equatable>: ObservableObject {
    @Published private(set) var preview: Value?
    private var isEditing = false
    private var pendingCommit: Task<Void, Never>?

    func update(_ value: Value, commit: @escaping @MainActor (Value) -> Void) {
        preview = value
        pendingCommit?.cancel()
        guard !isEditing else { return }
        // Keyboard/accessibility changes may arrive without a drag lifecycle.
        pendingCommit = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            guard !Task.isCancelled, let self, !self.isEditing, self.preview == value else { return }
            self.commit(commit)
        }
    }

    func editingChanged(_ editing: Bool, commit: @MainActor (Value) -> Void) {
        isEditing = editing
        pendingCommit?.cancel()
        if !editing { self.commit(commit) }
    }

    func commit(_ action: @MainActor (Value) -> Void) {
        pendingCommit?.cancel()
        pendingCommit = nil
        guard let preview else { return }
        self.preview = nil
        action(preview)
    }

    func cancel() {
        pendingCommit?.cancel()
        pendingCommit = nil
        preview = nil
        isEditing = false
    }
}

typealias AudioDelayAdjustment = AudioControlAdjustment<Double>

struct AudioDelayControl: View {
    @ObservedObject var adjustment: AudioDelayAdjustment
    let requested: Double
    let applied: Double?
    let outputLabel: String
    let identifier: String
    let commit: @MainActor (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Eklenen gecikme (ms)")
                Spacer()
                Text("\(adjustment.preview == nil ? "İstenen" : "Önizleme"): \((adjustment.preview ?? requested).formatted(.number.precision(.fractionLength(0)))) ms")
                    .monospacedDigit()
            }
            Slider(value: Binding(
                get: { adjustment.preview ?? requested },
                set: { adjustment.update($0, commit: commit) }
            ), in: 0...1000, step: 1) {
                Text("Eklenen gecikme (ms)")
            } minimumValueLabel: {
                Text("0")
            } maximumValueLabel: {
                Text("1000")
            } onEditingChanged: {
                adjustment.editingChanged($0, commit: commit)
            }
            .accessibilityLabel("\(outputLabel), eklenen gecikme, milisaniye")
            .accessibilityIdentifier(identifier)
            .help("Sürüklemeyi bıraktığınızda uygulanır. Çalarken kısa bir ses kesintisi olur.")

            Text(applied.map { "Uygulanan: \($0.formatted(.number.precision(.fractionLength(0...3)))) ms" }
                 ?? "Uygulanan: —")
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityIdentifier("\(identifier)Applied")
        }
        .onDisappear { adjustment.cancel() }
    }
}
