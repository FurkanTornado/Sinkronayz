import Combine
import CoreAudio
import Foundation

enum AudioOutputSelection {
    static func containsTwoDistinctAvailableOutputs(first: AudioDeviceID?, second: AudioDeviceID?, available: [AudioDeviceID]) -> Bool {
        guard let first, let second, first != second else { return false }
        let availableIDs = Set(available)
        return availableIDs.contains(first) && availableIDs.contains(second)
    }
}

// Values belong to the first/second selected output slots for this app session.
struct AudioDelaySettings: Equatable, Sendable {
    var firstMilliseconds: Double = 0
    var secondMilliseconds: Double = 0

    func validate() throws {
        guard [firstMilliseconds, secondMilliseconds].allSatisfy({ $0.isFinite && (0...1000).contains($0) }) else {
            throw AudioPathError.unsupported("Eklenen gecikme 0–1000 ms arasında sonlu bir değer olmalı.")
        }
    }

    // Control queue only, with exclusive ownership of an unstarted bridge.
    func configure(_ bridge: OpaquePointer, sourceRate: Double,
                   firstOutput: AudioDeviceID, secondOutput: AudioDeviceID) throws -> AppliedAudioDelays {
        try validate()
        var firstFrames: UInt32 = 0, secondFrames: UInt32 = 0
        guard PCMDelayFramesForMilliseconds(firstMilliseconds, sourceRate, &firstFrames),
              PCMDelayFramesForMilliseconds(secondMilliseconds, sourceRate, &secondFrames),
              PCMBridgeConfigureDelays(bridge, firstMilliseconds, secondMilliseconds) else {
            throw AudioPathError.unsupported("Eklenen gecikmeler mevcut PCM tampon kapasitesine veya kaynak biçimine uygun değil.")
        }
        return AppliedAudioDelays(requested: self, firstOutput: firstOutput, secondOutput: secondOutput,
                                  sourceRate: sourceRate, firstFrames: firstFrames, secondFrames: secondFrames)
    }
}

struct AppliedAudioDelays: Equatable, Sendable {
    let requested: AudioDelaySettings
    let firstOutput: AudioDeviceID
    let secondOutput: AudioDeviceID
    let sourceRate: Double
    let firstFrames: UInt32
    let secondFrames: UInt32
    var firstMilliseconds: Double { Double(firstFrames) * 1000 / sourceRate }
    var secondMilliseconds: Double { Double(secondFrames) * 1000 / sourceRate }
}

// Session-only selection-slot values, matching AudioDelaySettings. Reselecting a
// device while stopped intentionally retains that slot's request, not a profile.
struct AudioEqualizerSettings: Equatable, Sendable {
    var enabled = false
    var bassDB: Double = 0
    var midDB: Double = 0
    var trebleDB: Double = 0

    static let flat = AudioEqualizerSettings(enabled: true)
    static let bassRange = Double(PCMEqualizerBassMinimumGainDB)...Double(PCMEqualizerMaximumGainDB)
    static let midRange = Double(PCMEqualizerMidMinimumGainDB)...Double(PCMEqualizerMaximumGainDB)
    static let trebleRange = Double(PCMEqualizerTrebleMinimumGainDB)...Double(PCMEqualizerMaximumGainDB)

    func validate() throws {
        guard zip([bassDB, midDB, trebleDB], [Self.bassRange, Self.midRange, Self.trebleRange])
            .allSatisfy({ gain, range in gain.isFinite && range.contains(gain) }) else {
            throw AudioPathError.unsupported("EQ değerleri sonlu olmalı: Bass −6…+6 dB, Mid ve Treble −12…+6 dB.")
        }
    }

    fileprivate var pcmSettings: PCMEqualizerSettings {
        PCMEqualizerSettings(enabled: enabled, bassDB: bassDB, midDB: midDB, trebleDB: trebleDB)
    }
}

struct AudioOutputEqualizers: Equatable, Sendable {
    var first = AudioEqualizerSettings()
    var second = AudioEqualizerSettings()

    func validate() throws {
        try first.validate()
        try second.validate()
    }

    // Exclusive control-queue ownership of a fresh bridge, before any IOProc exists.
    // A failure discards this bridge through the session's normal cleanup path.
    func configure(_ bridge: OpaquePointer, firstOutput: AudioDeviceID,
                   secondOutput: AudioDeviceID) throws -> AppliedAudioEqualizers {
        try validate()
        guard PCMBridgeConfigureEqualizer(bridge, 0, first.pcmSettings),
              PCMBridgeConfigureEqualizer(bridge, 1, second.pcmSettings) else {
            throw AudioPathError.unsupported("Fiziksel çıkışların EQ yapılandırması hazırlanamadı.")
        }
        return AppliedAudioEqualizers(requested: self, firstOutput: firstOutput, secondOutput: secondOutput)
    }
}

struct AppliedAudioEqualizers: Equatable, Sendable {
    let requested: AudioOutputEqualizers
    let firstOutput: AudioDeviceID
    let secondOutput: AudioDeviceID
}

// Values belong to output slots for this session, independent of device profiles.
struct AudioLowPassSettings: Equatable, Sendable {
    var enabled = false
    var cutoffHz: Double = Double(PCMLowPassDefaultCutoffHz)

    func validate() throws {
        let minimum = Double(PCMLowPassMinimumCutoffHz)
        let maximum = Double(PCMLowPassMaximumCutoffHz)
        guard cutoffHz.isFinite, (minimum...maximum).contains(cutoffHz),
              cutoffHz.rounded() == cutoffHz,
              (Int(cutoffHz) - Int(PCMLowPassMinimumCutoffHz)) % Int(PCMLowPassCutoffStepHz) == 0 else {
            throw AudioPathError.unsupported("Low-pass frekansı 60–400 Hz arasında 5 Hz adımlı sonlu bir değer olmalı.")
        }
    }

    fileprivate var pcmSettings: PCMLowPassSettings {
        PCMLowPassSettings(enabled: enabled, cutoffHz: cutoffHz)
    }
}

struct AudioOutputLowPassFilters: Equatable, Sendable {
    var first = AudioLowPassSettings()
    var second = AudioLowPassSettings()

    func validate() throws {
        try first.validate()
        try second.validate()
    }

    // Exclusive ownership of the fresh bridge, before any IOProc exists.
    func configure(_ bridge: OpaquePointer, firstOutput: AudioDeviceID,
                   secondOutput: AudioDeviceID) throws -> AppliedAudioLowPassFilters {
        try validate()
        guard PCMBridgeConfigureLowPass(bridge, 0, first.pcmSettings),
              PCMBridgeConfigureLowPass(bridge, 1, second.pcmSettings) else {
            throw AudioPathError.unsupported("Fiziksel çıkışların low-pass yapılandırması hazırlanamadı.")
        }
        return AppliedAudioLowPassFilters(requested: self, firstOutput: firstOutput, secondOutput: secondOutput)
    }
}

struct AppliedAudioLowPassFilters: Equatable, Sendable {
    let requested: AudioOutputLowPassFilters
    let firstOutput: AudioDeviceID
    let secondOutput: AudioDeviceID
}

struct AudioSessionConfiguration: Sendable {
    let description: String
    let delays: AppliedAudioDelays
    let equalizers: AppliedAudioEqualizers
    let lowPassFilters: AppliedAudioLowPassFilters
}

@MainActor
final class AudioEngine: ObservableObject {
    enum State: Equatable {
        case ready, starting, running, stopping, failed(String)

        var label: String {
            switch self {
            case .ready: return "Hazır"
            case .starting: return "Başlatılıyor…"
            case .running: return "Çalışıyor"
            case .stopping: return "Durduruluyor…"
            case let .failed(message): return "Hata: \(message)"
            }
        }
    }

    @Published private(set) var state: State = .ready
    @Published private(set) var configuration = ""
    @Published private(set) var requestedDelays = AudioDelaySettings()
    // nil means no confirmed active configuration, including Start/Stop transitions.
    @Published private(set) var appliedDelays: AppliedAudioDelays?
    @Published private(set) var requestedEqualizers = AudioOutputEqualizers()
    @Published private(set) var appliedEqualizers: AppliedAudioEqualizers?
    @Published private(set) var requestedLowPassFilters = AudioOutputLowPassFilters()
    @Published private(set) var appliedLowPassFilters: AppliedAudioLowPassFilters?
    @Published private(set) var volumeFollowStatus: String?
    @Published private(set) var volumeFollowState = AudioVolumeFollowState()
    private lazy var volumeFollow: AudioVolumeFollow = {
        let follow = AudioVolumeFollow(hardware: volumeHardware ?? CoreAudioVolumeHardware(), defaults: volumeDefaults)
        follow.statusChanged = { [weak self] in self?.volumeFollowStatus = $0 }
        follow.stateChanged = { [weak self] in self?.volumeFollowState = $0 }
        return follow
    }()
    private let volumeHardware: VolumeHardware?
    private let volumeDefaults: UserDefaults
    private let worker: AudioEngineWorker
    private var generation = 0
    private var outputs: (first: AudioDeviceID, second: AudioDeviceID)?
    private var restartAfterStop = false
    private var stopError: String?

    init(volumeHardware: VolumeHardware? = nil, volumeDefaults: UserDefaults = .standard, worker: AudioEngineWorker = AudioEngineWorker()) {
        self.volumeDefaults = volumeDefaults
        self.volumeHardware = volumeHardware
        self.worker = worker
    }

    var canStart: Bool {
        switch state { case .ready, .failed: return true; default: return false }
    }
    var canStop: Bool {
        switch state { case .running, .starting, .stopping, .failed: return true; default: return false }
    }
    // A failed session must be explicitly stopped before the user can change its outputs.
    var canChangeSelection: Bool { state == .ready }

    func followerMaximum(for uid: String) -> Float? { volumeFollow.maximum(for: uid) }

    func setFollowerMaximum(_ value: Float, for uid: String) {
        volumeFollow.setMaximum(value, for: uid)
    }

    func start(firstOutput: AudioDeviceID, secondOutput: AudioDeviceID) {
        guard canStart else { return }
        outputs = (firstOutput, secondOutput)
        beginStart(firstOutput: firstOutput, secondOutput: secondOutput)
    }

    func setFirstDelay(milliseconds: Double) throws {
        try setDelays(AudioDelaySettings(firstMilliseconds: milliseconds, secondMilliseconds: requestedDelays.secondMilliseconds))
    }

    func setSecondDelay(milliseconds: Double) throws {
        try setDelays(AudioDelaySettings(firstMilliseconds: requestedDelays.firstMilliseconds, secondMilliseconds: milliseconds))
    }

    func setDelays(_ delays: AudioDelaySettings) throws {
        try delays.validate()
        guard delays != requestedDelays else { return }
        requestedDelays = delays
        if state == .running { stop(finalError: nil, restart: true) }
        // During Start/Stop retain the latest request. The completion either starts
        // that request or explicitly ends in Ready/Failed without automatic retry.
    }

    func setFirstEqualizer(_ settings: AudioEqualizerSettings) throws {
        try setEqualizers(AudioOutputEqualizers(first: settings, second: requestedEqualizers.second))
    }

    func setSecondEqualizer(_ settings: AudioEqualizerSettings) throws {
        try setEqualizers(AudioOutputEqualizers(first: requestedEqualizers.first, second: settings))
    }

    func resetFirstEqualizer() throws { try setFirstEqualizer(.flat) }
    func resetSecondEqualizer() throws { try setSecondEqualizer(.flat) }

    func setEqualizers(_ settings: AudioOutputEqualizers) throws {
        try settings.validate()
        guard settings != requestedEqualizers else { return }
        requestedEqualizers = settings
        if state == .running { stop(finalError: nil, restart: true) }
    }

    func setFirstLowPass(_ settings: AudioLowPassSettings) throws {
        try setLowPassFilters(AudioOutputLowPassFilters(first: settings, second: requestedLowPassFilters.second))
    }

    func setSecondLowPass(_ settings: AudioLowPassSettings) throws {
        try setLowPassFilters(AudioOutputLowPassFilters(first: requestedLowPassFilters.first, second: settings))
    }

    func setLowPassFilters(_ settings: AudioOutputLowPassFilters) throws {
        try settings.validate()
        guard settings != requestedLowPassFilters else { return }
        requestedLowPassFilters = settings
        if state == .running { stop(finalError: nil, restart: true) }
    }

    private func beginStart(firstOutput: AudioDeviceID, secondOutput: AudioDeviceID) {
        generation += 1
        let token = generation
        state = .starting
        configuration = ""
        appliedDelays = nil
        appliedEqualizers = nil
        appliedLowPassFilters = nil
        worker.start(firstOutput: firstOutput, secondOutput: secondOutput, delays: requestedDelays,
                     equalizers: requestedEqualizers, lowPassFilters: requestedLowPassFilters) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                switch result {
                case let .success(configuration):
                    // A queued failure may reach MainActor before the start result.
                    guard self.state == .starting else { return }
                    if self.requestedDelays != configuration.delays.requested ||
                        self.requestedEqualizers != configuration.equalizers.requested ||
                        self.requestedLowPassFilters != configuration.lowPassFilters.requested {
                        self.stop(finalError: nil, restart: true)
                        return
                    }
                    self.configuration = configuration.description
                    self.appliedDelays = configuration.delays
                    self.appliedEqualizers = configuration.equalizers
                    self.appliedLowPassFilters = configuration.lowPassFilters
                    self.state = .running
                    self.volumeFollow.start([firstOutput, secondOutput])
                case let .failure(error):
                    self.finishVolumeFollow()
                    self.configuration = ""; self.appliedDelays = nil; self.appliedEqualizers = nil; self.appliedLowPassFilters = nil
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    func stop() {
        stop(finalError: nil)
    }

    func selectedOutputBecameUnavailable() {
        switch state {
        case .starting, .running, .stopping, .failed:
            stop(finalError: "Seçili çıkış bağlantısı kesildi veya kullanılamıyor. Aygıtı yeniden bağlayıp Başlat'ı deneyin.")
        case .ready:
            break
        }
    }

    private func stop(finalError: String?, restart: Bool = false) {
        guard canStop else { return }
        restartAfterStop = restart
        if let finalError { stopError = finalError }
        // Explicit Stop/device loss can cancel a restart already waiting for cleanup.
        if state == .stopping { return }
        generation += 1
        let token = generation
        state = .stopping
        appliedDelays = nil
        appliedEqualizers = nil
        appliedLowPassFilters = nil
        configuration = ""
        worker.stop { [weak self] errors in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                let messages = [self.stopError].compactMap { $0 } + errors
                self.stopError = nil
                let shouldRestart = self.restartAfterStop && messages.isEmpty
                self.restartAfterStop = false
                if shouldRestart, let outputs = self.outputs {
                    self.beginStart(firstOutput: outputs.first, secondOutput: outputs.second)
                } else {
                    self.finishVolumeFollow()
                    self.outputs = nil
                    self.state = messages.isEmpty ? .ready : .failed(messages.joined(separator: "; "))
                }
            }
        }
    }

    private func finishVolumeFollow() {
        if worker.hasRetainedResources() {
            volumeFollow.suspendForCleanup()
        } else {
            volumeFollow.stop()
        }
    }

    // Application termination waits on the control queue, never on an audio callback/UI call.
    func shutdown() {
        generation += 1; restartAfterStop = false; stopError = nil
        let errors = worker.shutdown()
        finishVolumeFollow()
        outputs = nil; appliedDelays = nil; appliedEqualizers = nil; appliedLowPassFilters = nil; configuration = ""
        state = errors.isEmpty ? .ready : .failed(errors.joined(separator: "; "))
    }
}

protocol AudioSessionLifecycle: AnyObject, Sendable {
    var configuration: String { get }
    var appliedDelays: AppliedAudioDelays? { get }
    var appliedEqualizers: AppliedAudioEqualizers? { get }
    var appliedLowPassFilters: AppliedAudioLowPassFilters? { get }
    var hasResources: Bool { get }
    func start(firstOutput: AudioDeviceID, secondOutput: AudioDeviceID, delays: AudioDelaySettings,
               equalizers: AudioOutputEqualizers, lowPassFilters: AudioOutputLowPassFilters) throws
    @discardableResult func stop() -> [String]
}

final class AudioSessionFailureHandler: @unchecked Sendable {
    private let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    func report(_ message: String) { handler(message) }
}

// Mutable worker state is confined to `queue`; callers communicate through completions.
final class AudioEngineWorker: @unchecked Sendable {
    typealias SessionFactory = (DispatchQueue, AudioSessionFailureHandler) -> AudioSessionLifecycle

    private let queue = DispatchQueue(label: "com.sinkronayz.audio-control")
    private let sessionFactory: SessionFactory
    private var session: AudioSessionLifecycle?
    private var sessionGeneration: UInt64 = 0

    init(sessionFactory: @escaping SessionFactory = { queue, onFailure in
        SystemAudioSession(queue: queue, onFailure: { message in onFailure.report(message) })
    }) {
        self.sessionFactory = sessionFactory
    }

    func start(firstOutput: AudioDeviceID, secondOutput: AudioDeviceID,
               delays: AudioDelaySettings = AudioDelaySettings(),
               equalizers: AudioOutputEqualizers = AudioOutputEqualizers(),
               lowPassFilters: AudioOutputLowPassFilters = AudioOutputLowPassFilters(),
               completion: @escaping @Sendable (Result<AudioSessionConfiguration, Error>) -> Void) {
        queue.async { [self] in
            let cleanup = cleanupSession()
            guard cleanup.isEmpty, session == nil else {
                completion(.failure(AudioPathError.unsupported("Önceki ses kaynakları bırakılamadı: \(cleanup.joined(separator: "; "))")))
                return
            }
            let token = sessionGeneration
            let failureHandler = AudioSessionFailureHandler { [weak self] message in
                guard let self else { return }
                self.queue.async { [self] in
                    guard self.sessionGeneration == token, self.session != nil else { return }
                    let errors = self.cleanupSession()
                    completion(.failure(AudioPathError.unsupported(([message] + errors).joined(separator: "; "))))
                }
            }
            let newSession = sessionFactory(queue, failureHandler)
            session = newSession
            do {
                try delays.validate()
                try equalizers.validate()
                try lowPassFilters.validate()
                try newSession.start(firstOutput: firstOutput, secondOutput: secondOutput, delays: delays, equalizers: equalizers, lowPassFilters: lowPassFilters)
                guard let applied = newSession.appliedDelays, let appliedEQ = newSession.appliedEqualizers,
                      let appliedLowPass = newSession.appliedLowPassFilters else {
                    throw AudioPathError.unsupported("Etkin gecikme/EQ/low-pass yapılandırması doğrulanamadı.")
                }
                completion(.success(AudioSessionConfiguration(description: newSession.configuration, delays: applied, equalizers: appliedEQ, lowPassFilters: appliedLowPass)))
            } catch {
                let errors = cleanupSession()
                completion(.failure(AudioPathError.unsupported(([error.localizedDescription] + errors).joined(separator: "; "))))
            }
        }
    }

    func stop(completion: @escaping @Sendable ([String]) -> Void) {
        queue.async { [self] in completion(cleanupSession()) }
    }

    func hasRetainedResources() -> Bool {
        queue.sync { session?.hasResources ?? false }
    }

    @discardableResult func shutdown() -> [String] {
        queue.sync { cleanupSession() }
    }

    private func cleanupSession() -> [String] {
        sessionGeneration &+= 1 // Invalidate failures queued by any previous session.
        guard let session else { return [] }
        let errors = session.stop()
        if !session.hasResources { self.session = nil }
        return errors
    }
}
