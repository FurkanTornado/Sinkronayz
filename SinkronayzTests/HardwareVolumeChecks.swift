import AudioToolbox
import CoreAudio
import Foundation

// Manual T07/1 hardware check. This file is compiled as a standalone executable;
// it is intentionally not part of the Sinkronayz application target.
// Build: swiftc -parse-as-library -strict-concurrency=complete -warn-concurrency -warnings-as-errors SinkronayzTests/HardwareVolumeChecks.swift -framework AudioToolbox -framework CoreAudio -o /tmp/HardwareVolumeChecks
// Run: /tmp/HardwareVolumeChecks watch | /tmp/HardwareVolumeChecks write
@main
struct HardwareVolumeChecks {
    private static let macDeviceName = "MacBook Pro Speakers"
    private static let grundigDeviceName = "Grundig Solo+"

    static func main() {
        do {
            let devices = try outputDevices()
            guard let mac = uniqueDevice(named: macDeviceName, in: devices),
                  let grundig = uniqueDevice(named: grundigDeviceName, in: devices) else {
                throw CheckError.message("MacBook Pro Speakers ve Grundig Solo+ aygıtları tekil olarak bulunamadı: \(devices)")
            }

            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 1 else {
                print("Usage: HardwareVolumeChecks watch | write")
                print("Devices: \(devices.map { "\($0.name) [\($0.id)]" }.joined(separator: ", "))")
                return
            }

            switch arguments[0] {
            case "watch": try watch(mac: mac, grundig: grundig)
            case "write": try writeGrundig(grundig: grundig, mac: mac)
            default: throw CheckError.message("Mod watch veya write olmalı.")
            }
        } catch {
            fputs("HardwareVolumeChecks: \(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func watch(mac: Device, grundig: Device) throws -> Never {
        let queue = DispatchQueue(label: "HardwareVolumeChecks.watch")
        let registrations = ListenerRegistrations(queue: queue)
        let output = ChangePrinter()

        print("İzle başladı; yazma yapılmayacak. Ctrl-C ile bitir.")
        for device in [mac, grundig] {
            print("Aygıt: \(device.name) [\(device.id)]")
            reportAvailability(device.id, output: output, label: device.name)
            for property in [ObservedProperty.volume, .mute] where hasProperty(device.id, property.address) {
                try output.emitInitial(key: "\(device.name).\(property.label)", value: property.read(device.id))
                try registrations.add(device.id, property.address) {
                    do {
                        output.emitChange(key: "\(device.name).\(property.label)", value: try property.read(device.id))
                    } catch {
                        output.emitError("\(device.name).\(property.label) okunamadı: \(error.localizedDescription)")
                    }
                }
            }
        }

        let system = AudioObjectID(kAudioObjectSystemObject)
        for (selector, label) in [
            (kAudioHardwarePropertyDefaultOutputDevice, "Varsayılan çıkış"),
            (kAudioHardwarePropertyDefaultSystemOutputDevice, "Varsayılan sistem sesi çıkışı")
        ] {
            let defaultAddress = propertyAddress(selector)
            let initialDefault = try read(system, address: defaultAddress, initial: AudioDeviceID(0))
            let initialName = (try? deviceName(initialDefault)) ?? "Bilinmeyen aygıt"
            output.emitInitial(key: label, value: "\(initialName) [\(initialDefault)]")
            try registrations.add(system, defaultAddress) {
                do {
                    let newDefault = try read(system, address: defaultAddress, initial: AudioDeviceID(0))
                    let newName = (try? deviceName(newDefault)) ?? "Bilinmeyen aygıt"
                    output.emitChange(key: label, value: "\(newName) [\(newDefault)]")
                } catch {
                    output.emitError("\(label) okunamadı: \(error.localizedDescription)")
                }
            }
        }
        dispatchMain()
    }

    private static func writeGrundig(grundig: Device, mac: Device) throws {
        _ = InterruptFlag.shared
        let initialVolume = try readVolume(grundig.id)
        let initialMute = try readMute(grundig.id)
        guard isSettable(grundig.id, volumeAddress), isSettable(grundig.id, muteAddress) else {
            throw CheckError.message("Grundig ses ve sessiz özelliklerinin ikisi de geri yüklenebilir biçimde yazılabilir olmalı; hiçbir değişiklik yapılmadı.")
        }
        guard (0 ... 1).contains(initialVolume) else {
            throw CheckError.message("Grundig başlangıç sesi aralık dışında: \(initialVolume)")
        }

        let queue = DispatchQueue(label: "HardwareVolumeChecks.write-notifications")
        let volumeEvents = VolumeEventRecorder()
        let registrations = ListenerRegistrations(queue: queue)
        try registrations.add(grundig.id, volumeAddress) {
            do { volumeEvents.record(try readVolume(grundig.id)) }
            catch { volumeEvents.recordError(error.localizedDescription) }
        }
        try registrations.add(mac.id, volumeAddress) {
            do { volumeEvents.recordMacVolume(try readVolume(mac.id)) }
            catch { volumeEvents.recordError("Mac sesi: \(error.localizedDescription)") }
        }

        let originalMute = initialMute
        defer {
            // Restore both properties even if restoring one of them fails.
            do {
                try writeVolume(initialVolume, to: grundig.id)
                let restoredVolume = try readVolume(grundig.id)
                print("RESTORE volume: requested=\(format(initialVolume)) readback=\(format(restoredVolume))")
            } catch {
                fputs("RESTORE volume failed: \(error.localizedDescription)\n", stderr)
            }
            do {
                try writeMute(originalMute, to: grundig.id)
                print("RESTORE mute: \(originalMute ? "muted" : "unmuted")")
            } catch {
                fputs("RESTORE mute failed: \(error.localizedDescription)\n", stderr)
            }
            registrations.removeAll()
        }

        print("Yaz testi: Grundig [\(grundig.id)]; başlangıç volume=\(format(initialVolume)), mute=\(initialMute ? "1" : "0"); Mac volume=\(format(try readVolume(mac.id))).")
        print("Güvenlik sınırı: tüm istekler <= başlangıç volume; mute test boyunca değiştirilmiyor.")
        guard initialVolume > 0 else {
            print("Başlangıç sesi 0; üstüne çıkmadan ses kademesi yazma denemesi yapılamaz.")
            return
        }

        try checkInterrupt()
        let fractions: [Float32] = [0.92, 0.76, 0.53, 0.31, 0.12]
        var knownReadbacks: [Float32: Float32] = [:]
        for fraction in fractions {
            try checkInterrupt()
            let request = initialVolume * fraction
            guard request <= initialVolume else { throw CheckError.message("Güvenlik sınırı aşıldı; yazma durduruldu.") }
            let current = try readVolume(grundig.id)
            guard current <= initialVolume else { throw CheckError.message("Yazma öncesi Grundig sesi başlangıç değerini aştı; geri yükleme yapılacak.") }
            let eventIndex = volumeEvents.count
            let started = DispatchTime.now().uptimeNanoseconds
            try writeVolume(request, to: grundig.id)
            let setterReturned = DispatchTime.now().uptimeNanoseconds
            let readback = try readVolume(grundig.id)
            guard readback <= initialVolume else { throw CheckError.message("Grundig geri okuması başlangıç sesini aştı (\(format(readback))); geri yükleme yapılacak.") }
            knownReadbacks[request] = readback
            let setterMilliseconds = milliseconds(setterReturned - started)
            let event = volumeEvents.wait(after: eventIndex, matching: readback, timeout: 1.5)
            let notification = event.map { "\(milliseconds($0.uptime - started)) ms (\(format($0.value)))" } ?? "1.5 s içinde hedef değeri yok"
            print("WRITE request=\(format(request)) readback=\(format(readback)) setter=\(setterMilliseconds) ms notification=\(notification)")
            if let macReadback = volumeEvents.latestMacVolume {
                print("  Mac listener volume=\(format(macReadback)) (başlangıç \(format(try readVolume(mac.id))))")
            } else {
                print("  Mac listener: volume olayı yok")
            }
        }

        try checkInterrupt()
        let rapidFractions: [Float32] = [0.76, 0.31, 0.53, 0.12]
        let rapidStartIndex = volumeEvents.count
        let rapidStarted = DispatchTime.now().uptimeNanoseconds
        for fraction in rapidFractions {
            try checkInterrupt()
            let request = initialVolume * fraction
            guard request <= initialVolume else { throw CheckError.message("Güvenlik sınırı aşıldı; hızlı yazma durduruldu.") }
            try writeVolume(request, to: grundig.id)
        }
        let rapidSetterMilliseconds = milliseconds(DispatchTime.now().uptimeNanoseconds - rapidStarted)
        _ = volumeEvents.wait(after: rapidStartIndex, matching: try readVolume(grundig.id), timeout: 1.5)
        Thread.sleep(forTimeInterval: 0.25)
        let rapidFinal = try readVolume(grundig.id)
        guard rapidFinal <= initialVolume else { throw CheckError.message("Hızlı yazma geri okuması başlangıç sesini aştı; geri yükleme yapılacak.") }
        let lastRequest = initialVolume * rapidFractions.last!
        let expectedLast = knownReadbacks[lastRequest]
        let lastWon = expectedLast.map { abs(rapidFinal - $0) < 0.0005 } ?? false
        let rapidEvents = volumeEvents.events(after: rapidStartIndex)
        let uniqueRapidValues = Array(Set(rapidEvents.map { Int(($0.value * 1_000_000).rounded()) }))
            .sorted()
            .map { format(Float32($0) / 1_000_000) }
            .joined(separator: ",")
        print("RAPID requests=\(rapidFractions.map { format(initialVolume * $0) }.joined(separator: ",")) setters=\(rapidSetterMilliseconds) ms notifications=\(rapidEvents.count) values=\(uniqueRapidValues) finalReadback=\(format(rapidFinal)) lastValueWon=\(lastWon ? "yes" : "no/unclear")")
        print("MAC listener notifications=\(volumeEvents.macEventCount), current=\(format(try readVolume(mac.id)))")
        if let macReadback = volumeEvents.latestMacVolume {
            print("MAC final listener volume=\(format(macReadback)); current=\(format(try readVolume(mac.id)))")
        }
        try checkInterrupt()
        print("Yaz denemeleri tamamlandı; defer başlangıç volume ve mute değerlerini şimdi geri yükleyecek.")
    }

    private static func reportAvailability(_ device: AudioDeviceID, output: ChangePrinter, label: String) {
        for property in [ObservedProperty.volume, .mute] {
            let supported = hasProperty(device, property.address)
            let writable = supported && isSettable(device, property.address)
            output.emitInitial(key: "\(label).\(property.label) capability", value: "supported=\(supported), settable=\(writable), scope=output")
        }
    }

    private static let volumeAddress = propertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
    private static let muteAddress = propertyAddress(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)

    private static func readVolume(_ device: AudioDeviceID) throws -> Float32 {
        try read(device, address: volumeAddress, initial: Float32(0))
    }

    private static func readMute(_ device: AudioDeviceID) throws -> Bool {
        try read(device, address: muteAddress, initial: UInt32(0)) != 0
    }

    private static func writeVolume(_ value: Float32, to device: AudioDeviceID) throws {
        guard value.isFinite, (0 ... 1).contains(value) else { throw CheckError.message("AHS volume aralık dışı: \(value)") }
        try write(device, address: volumeAddress, value: value)
    }

    private static func writeMute(_ value: Bool, to device: AudioDeviceID) throws {
        try write(device, address: muteAddress, value: UInt32(value ? 1 : 0))
    }

    fileprivate static func read<T>(_ object: AudioObjectID, address: AudioObjectPropertyAddress, initial: T) throws -> T {
        var value = initial
        var address = address
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr else { throw CheckError.status("Core Audio property read", status) }
        return value
    }

    private static func write<T>(_ object: AudioObjectID, address: AudioObjectPropertyAddress, value: T) throws {
        var value = value
        var address = address
        let size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(object, &address, 0, nil, size, $0)
        }
        guard status == noErr else { throw CheckError.status("Core Audio property write", status) }
    }

    private static func hasProperty(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return AudioObjectHasProperty(object, &address)
    }

    private static func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(object, &address, &settable) == noErr && settable.boolValue
    }

    private static func outputDevices() throws -> [Device] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
        guard sizeStatus == noErr else { throw CheckError.status("Output device list size", sizeStatus) }
        let itemSize = MemoryLayout<AudioDeviceID>.stride
        guard size > 0, Int(size) % itemSize == 0 else { throw CheckError.message("HAL aygıt listesi boyutu geçersiz.") }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / itemSize)
        var actualSize = size
        let status = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &actualSize, $0.baseAddress!)
        }
        guard status == noErr else { throw CheckError.status("Output device list", status) }
        guard actualSize <= size, Int(actualSize) % itemSize == 0 else { throw CheckError.message("HAL aygıt listesi dönen boyutu geçersiz.") }
        let liveIDs = ids.prefix(Int(actualSize) / itemSize)
        return try liveIDs.filter(hasOutputStream).map { Device(id: $0, name: try deviceName($0)) }
    }

    private static func hasOutputStream(_ device: AudioDeviceID) -> Bool {
        var address = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return false }
        return size >= UInt32(MemoryLayout<AudioStreamID>.stride) && Int(size) % MemoryLayout<AudioStreamID>.stride == 0
    }

    private static func uniqueDevice(named name: String, in devices: [Device]) -> Device? {
        let matches = devices.filter { $0.name == name }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func deviceName(_ object: AudioObjectID) throws -> String {
        try read(object, address: propertyAddress(kAudioObjectPropertyName), initial: "" as CFString) as String
    }

    private static func propertyAddress(_ selector: AudioObjectPropertySelector,
                                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> String {
        String(format: "%.3f", Double(nanoseconds) / 1_000_000)
    }

    private static func format(_ value: Float32) -> String { String(format: "%.6f", value) }

    private static func checkInterrupt() throws {
        if InterruptFlag.shared.requested { throw CheckError.message("Ctrl-C alındı; başlangıç ayarları geri yükleniyor.") }
    }
}

private struct Device: CustomStringConvertible {
    let id: AudioDeviceID
    let name: String
    var description: String { "\(name) [\(id)]" }
}

private enum ObservedProperty {
    case volume
    case mute

    var label: String {
        switch self {
        case .volume: return "volume"
        case .mute: return "mute"
        }
    }
    var address: AudioObjectPropertyAddress {
        switch self {
        case .volume: return AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        case .mute: return AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        }
    }
    func read(_ device: AudioDeviceID) throws -> String {
        switch self {
        case .volume: return String(format: "%.6f", try HardwareVolumeChecks.read(device, address: address, initial: Float32(0)))
        case .mute: return try HardwareVolumeChecks.read(device, address: address, initial: UInt32(0)) == 0 ? "0 (unmuted)" : "1 (muted)"
        }
    }
}

private final class ListenerRegistrations {
    private struct Entry {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private let queue: DispatchQueue
    private var entries: [Entry] = []

    init(queue: DispatchQueue) { self.queue = queue }

    func add(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, handler: @escaping () -> Void) throws {
        var address = address
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
        guard status == noErr else { throw CheckError.status("Core Audio listener add", status) }
        entries.append(Entry(object: object, address: address, block: block))
    }

    func removeAll() {
        for entry in entries.reversed() {
            var address = entry.address
            _ = AudioObjectRemovePropertyListenerBlock(entry.object, &address, queue, entry.block)
        }
        entries.removeAll()
    }

    deinit { removeAll() }
}

private final class ChangePrinter {
    private let lock = NSLock()
    private var last: [String: String] = [:]

    func emitInitial(key: String, value: String) { emit(key: key, value: value, prefix: "INITIAL") }
    func emitChange(key: String, value: String) { emit(key: key, value: value, prefix: "CHANGE") }
    func emitError(_ message: String) { lock.withLock { printLine("ERROR \(message)") } }

    private func emit(key: String, value: String, prefix: String) {
        lock.withLock {
            guard prefix == "INITIAL" || last[key] != value else { return }
            last[key] = value
            printLine("\(prefix) \(key)=\(value)")
        }
    }

    private func printLine(_ message: String) {
        print("[\(ISO8601DateFormatter().string(from: Date()))] \(message)")
        fflush(stdout)
    }
}

private struct VolumeEvent {
    let uptime: UInt64
    let value: Float32
}

private final class VolumeEventRecorder: @unchecked Sendable {
    private let condition = NSCondition()
    private var events: [VolumeEvent] = []
    private var macVolume: Float32?
    private var macCount = 0
    private var errors: [String] = []

    var count: Int { condition.withLock { events.count } }
    var latestMacVolume: Float32? { condition.withLock { macVolume } }
    var macEventCount: Int { condition.withLock { macCount } }

    func record(_ value: Float32) {
        condition.withLock {
            events.append(VolumeEvent(uptime: DispatchTime.now().uptimeNanoseconds, value: value))
            condition.broadcast()
        }
    }

    func recordMacVolume(_ value: Float32) { condition.withLock { macVolume = value; macCount += 1 } }
    func recordError(_ message: String) { condition.withLock { errors.append(message); condition.broadcast() } }

    func wait(after index: Int, matching value: Float32, timeout: TimeInterval) -> VolumeEvent? {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        let tolerance = max(Float32(0.0005), abs(value) * 0.0001)
        while true {
            if let event = events.dropFirst(min(index, events.count)).first(where: { abs($0.value - value) <= tolerance }) {
                return event
            }
            if !condition.wait(until: deadline) { return nil }
        }
    }

    func events(after index: Int) -> [VolumeEvent] {
        condition.withLock { Array(events.dropFirst(min(index, events.count))) }
    }
}

private final class InterruptFlag: @unchecked Sendable {
    static let shared = InterruptFlag()
    private let lock = NSLock()
    private var value = false
    private var interruptSource: DispatchSourceSignal!
    private var terminateSource: DispatchSourceSignal!
    var requested: Bool { lock.withLock { value } }

    private init() {
        signal(SIGINT, SIG_IGN)
        interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "HardwareVolumeChecks.signal"))
        interruptSource.setEventHandler { [self] in lock.withLock { value = true } }
        interruptSource.resume()
        signal(SIGTERM, SIG_IGN)
        terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue(label: "HardwareVolumeChecks.terminate"))
        terminateSource.setEventHandler { [self] in lock.withLock { value = true } }
        terminateSource.resume()
    }
}

private enum CheckError: LocalizedError {
    case status(String, OSStatus)
    case message(String)

    var errorDescription: String? {
        switch self {
        case let .status(operation, status): return "\(operation) failed (Core Audio: \(status))."
        case let .message(text): return text
        }
    }
}
