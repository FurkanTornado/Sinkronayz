import AppKit
import SwiftUI

// Only an uncommitted UI preview lives here. AudioEngine remains the source of
// truth for requested/applied settings and owns all restart serialization.
@MainActor
class AudioControlAdjustment<Value: Equatable>: ObservableObject {
    @Published private(set) var preview: Value?
    private var isEditing = false
    private var pendingCommit: Task<Void, Never>?

    func update(_ value: Value, commit: @escaping @MainActor (Value) -> Void) {
        if isEditing && preview == value { return }
        preview = value
        pendingCommit?.cancel()
        guard !isEditing else { return }
        // Keyboard/accessibility changes may arrive without a drag lifecycle.
        pendingCommit = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            guard !Task.isCancelled, let self, !self.isEditing, self.preview == value else { return }
            self.commitPending(commit)
        }
    }

    func commitValue(_ value: Value, action: @MainActor (Value) -> Void) {
        suspendPendingCommit()
        preview = nil
        action(value)
    }

    func suspendPendingCommit() {
        pendingCommit?.cancel()
        pendingCommit = nil
    }

    func editingChanged(_ editing: Bool, commit: @MainActor (Value) -> Void) {
        isEditing = editing
        pendingCommit?.cancel()
        if !editing { self.commit(commit) }
    }

    func commit(_ action: @MainActor (Value) -> Void) {
        commitPending(action)
    }

    private func commitPending(_ action: @MainActor (Value) -> Void) {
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

// The native thumb tracks the raw position; only rounded values enter the model.
enum AudioSliderPosition {
    static func quantized(_ value: Double, in range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, value.rounded()))
    }
}

@MainActor
final class AudioDelayAdjustment: AudioControlAdjustment<Double> {
    @Published private(set) var draft: String?
    @Published private(set) var hasInvalidInput = false

    static func parse(_ text: String) -> Double? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(text), (0...1000).contains(value) else { return nil }
        return Double(value)
    }

    func displayed(_ requested: Double) -> Double { preview ?? requested }

    func beginTextEditing(requested: Double) {
        guard draft == nil else { return }
        suspendPendingCommit()
        draft = String(Int(displayed(requested)))
        hasInvalidInput = false
    }

    func editText(_ text: String) {
        guard draft != nil else { return }
        suspendPendingCommit()
        draft = text
        hasInvalidInput = false
    }

    // Invalid input is never applied. On focus loss it is discarded with feedback.
    @discardableResult
    func finishTextEditing(commit: @MainActor (Double) -> Void, discardInvalid: Bool) -> Bool {
        guard let draft else { return true }
        guard let value = Self.parse(draft) else {
            hasInvalidInput = true
            if discardInvalid {
                self.draft = nil
                super.commit(commit)
            }
            return false
        }
        self.draft = nil
        hasInvalidInput = false
        commitValue(value, action: commit)
        return true
    }

    func cancelTextEditing(commit: @MainActor (Double) -> Void) {
        draft = nil
        hasInvalidInput = false
        super.commit(commit)
    }

    func useSlider() {
        if draft != nil { draft = nil }
        if hasInvalidInput { hasInvalidInput = false }
    }

    func step(_ delta: Int, requested: Double, commit: @escaping @MainActor (Double) -> Void) {
        let current: Double
        if let draft {
            guard let parsed = Self.parse(draft) else { hasInvalidInput = true; return }
            current = parsed
        } else {
            current = displayed(requested)
        }
        let next = current + Double(delta)
        guard (0...1000).contains(next) else { return }
        if draft != nil { draft = String(Int(next)) }
        hasInvalidInput = false
        update(next, commit: commit)
    }

    override func commit(_ action: @MainActor (Double) -> Void) {
        if draft != nil {
            _ = finishTextEditing(commit: action, discardInvalid: true)
        }
        super.commit(action)
    }

    override func cancel() {
        draft = nil
        hasInvalidInput = false
        super.cancel()
    }
}

// Observe, but never consume, mouse-down events in the field's own window.
// macOS does not necessarily move keyboard focus when empty space is clicked.
struct DelayFocusDismissal: NSViewRepresentable {
    let active: Bool
    let dismiss: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.configure(active: active, dismiss: dismiss)
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    @MainActor
    final class MonitorView: NSView {
        private var monitor: Any?
        private var active = false
        private var dismiss: (() -> Void)?

        func configure(active: Bool, dismiss: @escaping () -> Void) {
            self.active = active
            self.dismiss = dismiss
            updateMonitor()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateMonitor()
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func updateMonitor() {
            stopMonitoring()
            guard active, window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, self.active, let window = self.window, event.window === window,
                      let editor = window.firstResponder as? NSTextView,
                      let field = editor.delegate as? NSTextField,
                      field.currentEditor() === editor,
                      self.convert(self.bounds, to: nil).intersects(field.convert(field.bounds, to: nil))
                else { return event }
                let location = field.convert(event.locationInWindow, from: nil)
                guard !field.bounds.contains(location) else { return event }
                self.dismiss?()
                window.makeFirstResponder(nil)
                return event
            }
        }
    }
}

struct AudioDelayControl: View {
    @ObservedObject var adjustment: AudioDelayAdjustment
    let requested: Double
    let currentRequested: @MainActor () -> Double
    let applied: Double?
    let outputLabel: String
    let identifier: String
    let commit: @MainActor (Double) -> Void
    @FocusState private var fieldFocused: Bool
    @State private var dragPosition: Double?
    @State private var dragging = false

    private var displayed: Double { adjustment.displayed(requested) }
    private var stepValue: Double? { adjustment.draft.map(AudioDelayAdjustment.parse) ?? displayed }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Eklenen gecikme")
                    .font(.headline)
                Spacer()
                Text(adjustment.draft != nil ? "Düzenleme" : adjustment.preview == nil ? "İstenen" : "Önizleme")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button { adjustment.step(-1, requested: currentRequested(), commit: commit) } label: {
                    Image(systemName: "minus")
                }
                .disabled(stepValue == nil || stepValue == 0)
                .accessibilityLabel("\(outputLabel), gecikmeyi 1 ms azalt")
                .accessibilityIdentifier("\(identifier)Decrement")
                TextField("Gecikme (ms)", text: Binding(
                    get: { adjustment.draft ?? String(Int(displayed)) },
                    set: { adjustment.editText($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 55)
                .focused($fieldFocused)
                .background(DelayFocusDismissal(active: fieldFocused) {
                    _ = adjustment.finishTextEditing(commit: commit, discardInvalid: true)
                    fieldFocused = false
                })
                .accessibilityLabel("\(outputLabel), istenen gecikme, milisaniye")
                .accessibilityIdentifier("\(identifier)Input")
                .onSubmit {
                    if adjustment.finishTextEditing(commit: commit, discardInvalid: false) { fieldFocused = false }
                }
                .onExitCommand {
                    adjustment.cancelTextEditing(commit: commit)
                    fieldFocused = false
                }
                .onMoveCommand { direction in
                    guard fieldFocused else { return }
                    if direction == .up { adjustment.step(1, requested: currentRequested(), commit: commit) }
                    if direction == .down { adjustment.step(-1, requested: currentRequested(), commit: commit) }
                }
                Text("ms")
                Button { adjustment.step(1, requested: currentRequested(), commit: commit) } label: {
                    Image(systemName: "plus")
                }
                .disabled(stepValue == nil || stepValue == 1000)
                .accessibilityLabel("\(outputLabel), gecikmeyi 1 ms artır")
                .accessibilityIdentifier("\(identifier)Increment")
            }
            Slider(value: Binding(
                get: { dragPosition ?? displayed },
                set: { position in
                    adjustment.useSlider()
                    if dragging { dragPosition = position }
                    adjustment.update(AudioSliderPosition.quantized(position, in: 0...1000), commit: commit)
                }
            ), in: 0...1000) {
                Text("Eklenen gecikme (ms)")
            } minimumValueLabel: {
                Text("0")
            } maximumValueLabel: {
                Text("1000")
            } onEditingChanged: { editing in
                dragging = editing
                dragPosition = editing ? displayed : nil
                adjustment.editingChanged(editing) { value in
                    if value != currentRequested() { commit(value) }
                }
            }
            .labelsHidden()
            .accessibilityLabel("\(outputLabel), eklenen gecikme, milisaniye")
            .accessibilityIdentifier(identifier)
            .help("Sürüklemeyi bıraktığınızda uygulanır. Çalarken kısa bir ses kesintisi olur.")

            if adjustment.hasInvalidInput {
                Text("Geçersiz giriş: 0–1000 arasında tam sayı girin.")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(applied.map { "Uygulanan: \($0.formatted(.number.precision(.fractionLength(0...3)))) ms" }
                 ?? "Uygulanan: —")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityIdentifier("\(identifier)Applied")
        }
        .onChange(of: adjustment.preview) { previous, current in
            if dragging && previous != nil && current == nil {
                dragging = false
                dragPosition = nil
            }
        }
        .onChange(of: fieldFocused) { _, focused in
            if focused { adjustment.beginTextEditing(requested: requested) }
            else { _ = adjustment.finishTextEditing(commit: commit, discardInvalid: true) }
        }
        .onDisappear {
            dragging = false
            dragPosition = nil
            adjustment.cancel()
        }
    }
}
