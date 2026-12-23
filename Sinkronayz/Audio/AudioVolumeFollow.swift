import AudioToolbox
import CoreAudio
import Foundation

struct AudioVolumeFollowState: Equatable, Sendable {
    var leaderID: AudioDeviceID?
    var followerID: AudioDeviceID?
    var followerUID: String?
    var followerMaximum: Float?
}

// All access and notifications run on the main actor, outside the IO callbacks.
@MainActor
protocol VolumeHardware {
    func defaultOutput() throws -> AudioDeviceID
    func uid(_ id: AudioDeviceID) throws -> String
    func isDeviceAvailable(_ id: AudioDeviceID) -> Bool
    func volume(_ id: AudioDeviceID) throws -> Float
    func mute(_ id: AudioDeviceID) throws -> Bool
    func setVolume(_ value: Float, _ id: AudioDeviceID) throws
    func setMute(_ value: Bool, _ id: AudioDeviceID) throws
    func observe(_ ids: [AudioDeviceID], change: @escaping @MainActor () -> Void) throws
    func removeObservers()
}

@MainActor
final class CoreAudioVolumeHardware: VolumeHardware {
    private let notificationQueue = DispatchQueue(label: "com.sinkronayz.volume-follow-notifications")
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    private func address(_ selector: AudioObjectPropertySelector, output: Bool = true) -> AudioObjectPropertyAddress {
        AudioHardwareAccess.address(selector, output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal)
    }

    private func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T, output: Bool = true) throws -> T {
        try AudioHardwareAccess.read(id, selector, initial, scope: output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal)
    }

    private func write<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: T) throws {
        var property = address(selector)
        var writable = DarwinBoolean(false)
        try AudioHardwareAccess.check(AudioObjectIsPropertySettable(id, &property, &writable), "Ses özelliğini denetleme")
        guard writable.boolValue else { throw AudioPathError.unsupported("Aygıt ses ayarı yazılamıyor.") }
        var value = value
        try withUnsafePointer(to: &value) {
            try AudioHardwareAccess.check(AudioObjectSetPropertyData(id, &property, 0, nil, UInt32(MemoryLayout<T>.size), $0), "Ses ayarını yazma")
        }
    }

    func defaultOutput() throws -> AudioDeviceID {
        try AudioHardwareAccess.read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
    }
    func uid(_ id: AudioDeviceID) throws -> String { try AudioHardwareAccess.uid(id, kAudioDevicePropertyDeviceUID) }
    func isDeviceAvailable(_ id: AudioDeviceID) -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let devices = try? AudioHardwareAccess.ids(system, kAudioHardwarePropertyDevices) else { return true }
        guard devices.contains(AudioObjectID(id)) else { return false }
        guard let alive = try? AudioHardwareAccess.read(id, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) else { return true }
        return alive != 0
    }
    func volume(_ id: AudioDeviceID) throws -> Float {
        try read(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float(0))
    }
    func mute(_ id: AudioDeviceID) throws -> Bool {
        try read(id, kAudioDevicePropertyMute, UInt32(0)) != 0
    }
    func setVolume(_ value: Float, _ id: AudioDeviceID) throws {
        try write(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, value)
    }
    func setMute(_ value: Bool, _ id: AudioDeviceID) throws {
        try write(id, kAudioDevicePropertyMute, UInt32(value ? 1 : 0))
    }
    func observe(_ ids: [AudioDeviceID], change: @escaping @MainActor () -> Void) throws {
        removeObservers()
        let system = AudioObjectID(kAudioObjectSystemObject)
        let targets = [(system, address(kAudioHardwarePropertyDefaultOutputDevice, output: false))]
            + ids.flatMap { id in
                [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute].compactMap { selector -> (AudioObjectID, AudioObjectPropertyAddress)? in
                    var property = address(selector)
                    return AudioObjectHasProperty(id, &property) ? (id, property) : nil
                }
            }
        do {
            for (id, property) in targets {
                var property = property
                let block: AudioObjectPropertyListenerBlock = { _, _ in
                    Task { @MainActor in change() }
                }
                try AudioHardwareAccess.check(AudioObjectAddPropertyListenerBlock(id, &property, notificationQueue, block), "Ses dinleyicisini ekleme")
                listeners.append((id, property, block))
            }
        } catch {
            removeObservers()
            throw error
        }
    }
    func removeObservers() {
        for (id, property, block) in listeners.reversed() {
            var property = property
            _ = AudioObjectRemovePropertyListenerBlock(id, &property, notificationQueue, block)
        }
        listeners.removeAll()
    }
}

@MainActor
final class AudioVolumeFollow {
    private let hardware: VolumeHardware
    private let defaults: UserDefaults
    private var selected: [AudioDeviceID] = []
    private var leader: AudioDeviceID?
    private var follower: AudioDeviceID?
    private var ownedMute: (id: AudioDeviceID?, uid: String)?
    private var lastVolume: Float?
    private var lastMute: Bool?
    private var maxima: [String: Float] = [:]
    private var observationIssue: String?
    private var volumeIssue: String?
    private var muteIssue: String?
    private var paused = false
    private var generation = 0
    private(set) var status: String?
    var statusChanged: ((String?) -> Void)?
    private(set) var state = AudioVolumeFollowState()
    var stateChanged: ((AudioVolumeFollowState) -> Void)?

    init(hardware: VolumeHardware, defaults: UserDefaults = .standard) {
        self.hardware = hardware
        self.defaults = defaults
    }

    func start(_ ids: [AudioDeviceID]) {
        if selected == ids { refresh(); return }
        removeObservation()
        selected = ids
        generation += 1
        let token = generation
        observationIssue = nil
        do {
            try hardware.observe(ids) { [weak self] in
                guard let self, self.generation == token else { return }
                self.refresh()
            }
        } catch { observationIssue = error.localizedDescription }
        refresh()
    }

    func maximum(for uid: String) -> Float? {
        if let value = maxima[uid] { return value }
        guard let number = defaults.object(forKey: "volumeFollow.maximum." + uid) as? NSNumber else { return nil }
        let value = number.floatValue
        return value.isFinite && (0...1).contains(value) ? value : nil
    }

    func setMaximum(_ value: Float, for uid: String) {
        guard value.isFinite else { return }
        let value = min(1, max(0, value))
        maxima[uid] = value
        defaults.set(value, forKey: "volumeFollow.maximum." + uid)
        if state.followerUID == uid {
            var next = state
            next.followerMaximum = value
            publishState(next)
        }
        if let follower, (try? hardware.uid(follower)) == uid { refresh(force: true) }
    }

    private func report(_ message: String?) {
        guard status != message else { return }
        status = message
        statusChanged?(message)
    }

    private func publishState(_ next: AudioVolumeFollowState) {
        guard state != next else { return }
        state = next
        stateChanged?(next)
    }

    private func isUnavailableError(_ error: Error) -> Bool {
        if case let AudioPathError.status(_, status) = error {
            return status == kAudioHardwareBadDeviceError || status == kAudioHardwareBadObjectError
        }
        return false
    }

    private func releaseMute() throws {
        guard let owned = ownedMute, let id = owned.id else { return }
        let actualUID: String
        do {
            actualUID = try hardware.uid(id)
        } catch {
            if isUnavailableError(error) || !hardware.isDeviceAvailable(id) {
                // Retain only the UID so a reconnected device with a new ID can reconcile safely.
                ownedMute = (nil, owned.uid)
                return
            }
            throw error
        }
        guard actualUID == owned.uid else {
            // IDs can be reused after disconnection; never touch a different device.
            ownedMute = (nil, owned.uid)
            return
        }
        if try hardware.mute(id) { try hardware.setMute(false, id) }
        ownedMute = nil
    }

    private func reconcileOwnedMute(leader: AudioDeviceID, leaderUID: String?,
                                    follower: AudioDeviceID, followerUID: String) {
        guard let owned = ownedMute else { return }
        if owned.id == follower && owned.uid == followerUID { return }
        let hadPendingIssue = muteIssue != nil
        if owned.id != nil {
            do {
                try releaseMute()
                if ownedMute == nil && hadPendingIssue { muteIssue = nil }
            } catch {
                muteIssue = error.localizedDescription
                return
            }
        }
        guard let pending = ownedMute, pending.id == nil else { return }
        if pending.uid == followerUID {
            ownedMute = (follower, followerUID)
            if hadPendingIssue { muteIssue = nil }
        } else if let leaderUID, pending.uid == leaderUID {
            ownedMute = (leader, leaderUID)
            do {
                try releaseMute()
                if hadPendingIssue { muteIssue = nil }
            } catch {
                muteIssue = error.localizedDescription
            }
        } else {
            // Neither selected device matches the old UID; do not block the new session.
            ownedMute = nil
            if hadPendingIssue { muteIssue = nil }
        }
    }

    func refresh(force: Bool = false) {
        guard selected.count == 2 else { return }
        do {
            let current = try hardware.defaultOutput()
            guard selected.contains(current), let other = selected.first(where: { $0 != current }) else {
                // Pause all writes until a selected device becomes default again.
                paused = true
                publishState(AudioVolumeFollowState())
                report("Varsayılan çıkış seçili aygıtlardan biri değil; ses takibi duraklatıldı.")
                return
            }
            if paused { lastVolume = nil; paused = false }
            if leader != current || follower != other {
                leader = current; follower = other
                lastVolume = nil; lastMute = nil
                volumeIssue = nil; muteIssue = nil
            }
            let currentUID = try? hardware.uid(current)
            let uid = try hardware.uid(other)
            publishState(AudioVolumeFollowState(leaderID: current, followerID: other, followerUID: uid, followerMaximum: maximum(for: uid)))
            reconcileOwnedMute(leader: current, leaderUID: currentUID, follower: other, followerUID: uid)
            do {
                let muted = try hardware.mute(current)
                let otherMuted = try hardware.mute(other)
                if ownedMute?.id == other && ownedMute?.uid == uid && !otherMuted { ownedMute = nil }
                if !muted && ownedMute != nil { try releaseMute(); muteIssue = nil }
                if lastMute != muted {
                    if muted && !otherMuted && ownedMute == nil {
                        try hardware.setMute(true, other)
                        ownedMute = (other, uid)
                    } else if !muted {
                        try releaseMute()
                    }
                    lastMute = muted
                    if ownedMute == nil || (ownedMute?.id == other && ownedMute?.uid == uid) {
                        muteIssue = nil
                    }
                }
                if muteIssue != nil && ownedMute == nil && lastMute == false { muteIssue = nil }
            } catch {
                muteIssue = error.localizedDescription
                // Do not repeatedly attempt a failed mute write on its own notifications.
                lastMute = try? hardware.mute(current)
            }
            do {
                let volume = try hardware.volume(current)
                guard volume.isFinite, (0...1).contains(volume) else {
                    throw AudioPathError.unsupported("Ana çıkışın ses seviyesi okunamadı.")
                }
                var maximum = maximum(for: uid)
                if maximum == nil {
                    let initial = volume > 0 ? min(1, max(0, try hardware.volume(other) / volume)) : 1
                    guard initial.isFinite else { throw AudioPathError.unsupported("Takip eden ses seviyesi okunamadı.") }
                    maxima[uid] = initial
                    defaults.set(initial, forKey: "volumeFollow.maximum." + uid)
                    maximum = initial
                    publishState(AudioVolumeFollowState(leaderID: current, followerID: other, followerUID: uid, followerMaximum: initial))
                }
                if force || lastVolume != volume || volumeIssue != nil {
                    let target = volume * (maximum ?? 1)
                    // Pass the scalar to the device; do not round small positive values to zero.
                    let actual = try hardware.volume(other)
                    if actual != target { try hardware.setVolume(target, other) }
                    lastVolume = volume
                    volumeIssue = nil
                }
            } catch { volumeIssue = error.localizedDescription }
            let issues = [observationIssue, volumeIssue, muteIssue].compactMap { $0 }
            report(issues.isEmpty ? nil : issues.joined(separator: "; "))
        } catch {
            publishState(AudioVolumeFollowState())
            report(error.localizedDescription)
        }
    }

    private func removeObservation() {
        generation += 1
        hardware.removeObservers()
        selected = []
    }

    // If HAL teardown failed, retain the mute until a later successful cleanup.
    func suspendForCleanup() {
        removeObservation()
        publishState(AudioVolumeFollowState())
        report("Ses kaynakları henüz bırakılamadı; sessiz ayarı korundu.")
    }

    // Call only after the output IO has stopped.
    func stop() {
        removeObservation()
        var stopIssue: String?
        do { try releaseMute() } catch { stopIssue = error.localizedDescription }
        leader = nil; follower = nil; lastVolume = nil; lastMute = nil
        observationIssue = nil; volumeIssue = nil; muteIssue = nil; paused = false
        publishState(AudioVolumeFollowState())
        report(stopIssue)
    }
}
