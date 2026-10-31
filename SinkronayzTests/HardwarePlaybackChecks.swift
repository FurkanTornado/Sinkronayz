import CoreAudio
import Foundation

// Opt-in real engine check. Run in a locally signed .app with the capture usage
// description. Optional --speech plays system speech from a separate source process.
// Counters only: no recording, microphone, device-setting writes or acoustic claim.
@main
struct HardwarePlaybackChecks {
    @MainActor static func main() async throws {
        let catalog = AudioOutputDeviceCatalog()
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 2 || (args.count == 3 && args[2] == "--speech"),
              let first = UInt32(args[0]), let second = UInt32(args[1]),
              AudioOutputSelection.containsTwoDistinctAvailableOutputs(
                first: first, second: second, available: catalog.devices.map(\.id)) else {
            print("Supply two distinct live device IDs, optionally --speech: \(catalog.devices)")
            return
        }
        let speech = args.count == 3
        let originalDefault = try defaultOutput()
        let originalRates = try rates(first, second)
        let monitor = HardwareSessionMonitor()
        let engine = AudioEngine(worker: AudioEngineWorker { queue, handler in
            let session = SystemAudioSession(queue: queue, onFailure: { handler.report($0) })
            monitor.attach(session, queue: queue)
            return session
        })
        let firstAdjustment = AudioEqualizerAdjustment(), secondAdjustment = AudioEqualizerAdjustment()
        let commitFirst: @MainActor (AudioEqualizerSettings) -> Void = { try! engine.setFirstEqualizer($0) }
        let commitSecond: @MainActor (AudioEqualizerSettings) -> Void = { try! engine.setSecondEqualizer($0) }
        defer { firstAdjustment.cancel(); secondAdjustment.cancel(); engine.shutdown() }
        engine.start(firstOutput: first, secondOutput: second)
        try await running(engine)
        try require(engine.appliedDelays?.firstFrames == 0 && engine.appliedDelays?.secondFrames == 0)
        try await observe(engine, monitor: monitor, speech: speech)
        try engine.setFirstDelay(milliseconds: 160)
        try require(engine.appliedDelays == nil && engine.state == .stopping)
        try await running(engine)
        try require(engine.appliedDelays?.requested == AudioDelaySettings(firstMilliseconds: 160, secondMilliseconds: 0))
        try await observe(engine, monitor: monitor, speech: speech)
        try engine.setSecondDelay(milliseconds: 1000)
        try await running(engine)
        try require(engine.appliedDelays?.requested == AudioDelaySettings(firstMilliseconds: 160, secondMilliseconds: 1000))
        try await observe(engine, monitor: monitor, speech: speech)
        let firstEQ = AudioEqualizerSettings(enabled: true, bassDB: -3, midDB: 1, trebleDB: -2)
        let secondEQ = AudioEqualizerSettings(enabled: true, bassDB: 2, midDB: -3, trebleDB: 1)
        let retainedDelays = engine.requestedDelays
        let beforeDrag = engine.appliedEqualizers
        firstAdjustment.editingChanged(true, commit: commitFirst)
        for value in -6 ... -3 {
            firstAdjustment.updateBand(\.bassDB, value: Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
        }
        firstAdjustment.updateBand(\.midDB, value: 1, requested: engine.requestedEqualizers.first, commit: commitFirst)
        firstAdjustment.updateBand(\.trebleDB, value: -2, requested: engine.requestedEqualizers.first, commit: commitFirst)
        try await Task.sleep(for: .milliseconds(350))
        try require(engine.state == .running && engine.appliedEqualizers == beforeDrag)
        firstAdjustment.editingChanged(false, commit: commitFirst)
        firstAdjustment.setEnabled(true, requested: engine.requestedEqualizers.first, commit: commitFirst)
        try require(engine.appliedEqualizers == nil && engine.state == .stopping)
        secondAdjustment.updateBand(\.bassDB, value: 2, requested: engine.requestedEqualizers.second, commit: commitSecond)
        secondAdjustment.updateBand(\.midDB, value: -3, requested: engine.requestedEqualizers.second, commit: commitSecond)
        secondAdjustment.updateBand(\.trebleDB, value: 1, requested: engine.requestedEqualizers.second, commit: commitSecond)
        secondAdjustment.setEnabled(true, requested: engine.requestedEqualizers.second, commit: commitSecond)
        try await running(engine)
        try require(engine.appliedEqualizers == AppliedAudioEqualizers(
            requested: AudioOutputEqualizers(first: firstEQ, second: secondEQ), firstOutput: first, secondOutput: second))
        try require(engine.appliedDelays?.requested == retainedDelays)
        try await observe(engine, monitor: monitor, speech: speech)
        var bypassed = firstEQ; bypassed.enabled = false
        firstAdjustment.setEnabled(false, requested: engine.requestedEqualizers.first, commit: commitFirst)
        secondAdjustment.resetEqualizer { try! engine.resetSecondEqualizer() }
        try await running(engine)
        try require(engine.appliedEqualizers?.requested == AudioOutputEqualizers(first: bypassed, second: .flat))
        try require(engine.appliedDelays?.requested == retainedDelays)
        try await observe(engine, monitor: monitor, speech: speech)
        engine.stop()
        try await ready(engine)
        try require(!monitor.snapshot().hasResources && engine.appliedDelays == nil && engine.appliedEqualizers == nil)
        firstAdjustment.setEnabled(true, requested: engine.requestedEqualizers.first, commit: commitFirst)
        engine.start(firstOutput: first, secondOutput: second)
        try await running(engine)
        try require(engine.appliedDelays?.requested == engine.requestedDelays)
        try require(engine.appliedEqualizers?.requested == engine.requestedEqualizers)
        try await observe(engine, monitor: monitor, speech: speech)
        engine.stop(); try await ready(engine)
        engine.stop()
        try require(!monitor.snapshot().hasResources)
        try require(defaultOutput() == originalDefault)
        try require(rates(first, second) == originalRates)
        print("Hardware engine IO/lifecycle: PASS; delays 0/0 → 160/0 → 160/1000 ms, independent EQ → bypass/Flat → stopped EQ/Start, delay retention, clean teardown, default/rates unchanged. Acoustic acceptance pending.")
    }

    @MainActor private static func running(_ engine: AudioEngine) async throws {
        for _ in 0..<2000 {
            if engine.state == .running { return }
            if case let .failed(message) = engine.state { throw AudioPathError.unsupported(message) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AudioPathError.unsupported("Hardware start/reconfiguration timed out")
    }

    @MainActor private static func ready(_ engine: AudioEngine) async throws {
        for _ in 0..<2000 {
            if engine.state == .ready { return }
            if case let .failed(message) = engine.state { throw AudioPathError.unsupported(message) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AudioPathError.unsupported("Hardware cleanup timed out")
    }

    @MainActor private static func observe(_ engine: AudioEngine, monitor: HardwareSessionMonitor, speech: Bool) async throws {
        print("ACTIVE: \(engine.configuration); delays=\(String(describing: engine.appliedDelays)); EQ=\(String(describing: engine.appliedEqualizers))")
        fflush(stdout)
        let source = Process()
        if speech {
            source.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            source.arguments = ["-v", "Yelda", "Sinkronayz bağımsız gecikme motoru denemesi."]
            try source.run()
        }
        defer { if source.isRunning { source.terminate() } }
        try await Task.sleep(for: .seconds(5))
        try require(engine.state == .running)
        guard let stats = monitor.snapshot().statistics else { throw AudioPathError.unsupported("Missing active bridge") }
        print("PCM capture=\(stats.inputFrames)/\(stats.nonSilentFrames) outputs=\(stats.firstFrames)/\(stats.secondFrames) nonSilent=\(stats.firstNonSilentFrames)/\(stats.secondNonSilentFrames) faults=\(stats.invalidBuffers)/\(stats.overflowFrames)/\(stats.underrunFrames)")
        try require(stats.inputFrames > 0 && stats.firstFrames > 0 && stats.secondFrames > 0)
        try require(stats.invalidBuffers == 0 && stats.overflowFrames == 0 && stats.underrunFrames == 0)
        if speech { try require(stats.nonSilentFrames > 0 && stats.firstNonSilentFrames > 0 && stats.secondNonSilentFrames > 0) }
        fflush(stdout)
    }

    private static func require(_ condition: Bool) throws {
        if !condition { throw AudioPathError.unsupported("Hardware IO assertion failed") }
    }

    private static func defaultOutput() throws -> AudioDeviceID {
        try AudioHardwareAccess.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
    }
    private static func rates(_ first: AudioDeviceID, _ second: AudioDeviceID) throws -> [Float64] {
        try [first, second].map { try AudioHardwareAccess.read($0, kAudioDevicePropertyNominalSampleRate, Float64(0)) }
    }
}

// Session inspection always executes on its owning control queue, outside callbacks.
private final class HardwareSessionMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (SystemAudioSession, DispatchQueue)?
    func attach(_ session: SystemAudioSession, queue: DispatchQueue) { lock.withLock { current = (session, queue) } }
    func snapshot() -> (statistics: PCMBridgeStats?, hasResources: Bool) {
        guard let (session, queue) = lock.withLock({ current }) else { return (nil, false) }
        return queue.sync { (session.statistics, session.hasResources) }
    }
}
