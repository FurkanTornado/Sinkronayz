import Combine
import CoreAudio
import Foundation

struct AudioOutputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
}

enum AudioBufferListBounds {
    static let maximumByteCount = AudioHardwarePropertyBounds.maximumByteCount

    static func isAllowedAllocationSize(_ byteCount: Int) -> Bool {
        byteCount >= MemoryLayout<AudioBufferList>.size && byteCount <= maximumByteCount
    }

    static func validatedBufferCount(in bytes: UnsafeRawBufferPointer) -> Int? {
        guard isAllowedAllocationSize(bytes.count), let baseAddress = bytes.baseAddress else { return nil }
        let countOffset = MemoryLayout<AudioBufferList>.offset(of: \.mNumberBuffers)!
        let bufferOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        let declaredCount = baseAddress.advanced(by: countOffset)
            .assumingMemoryBound(to: UInt32.self).pointee
        let availableCount = (bytes.count - bufferOffset) / MemoryLayout<AudioBuffer>.stride
        guard Int(declaredCount) <= availableCount else { return nil }
        return Int(declaredCount)
    }
}

@MainActor
final class AudioOutputDeviceCatalog: ObservableObject {
    @Published private(set) var devices: [AudioOutputDevice] = []
    @Published private(set) var errorDescription: String?
    @Published private(set) var listenerWarning: String?

    // HAL object teardown may wait for notification delivery while the main thread
    // is waiting for engine shutdown. Deliver independently, then hop to MainActor.
    private let listenerQueue = DispatchQueue(label: "com.sinkronayz.catalog-notifications")
    private var devicesListener: AudioDeviceListListener?

    init() {
        installDeviceListListener()
        refresh()
    }

    deinit {
        devicesListener?.remove()
    }

    func refresh() {
        do {
            devices = try Self.readOutputDevices()
            errorDescription = nil
        } catch {
            devices = []
            errorDescription = error.localizedDescription
        }
    }

    private func installDeviceListListener() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }

        var address = Self.deviceListAddress
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            listener
        )

        guard status == noErr else {
            listenerWarning = "Aygıt değişiklikleri otomatik izlenemiyor. Listeyi Yenile ile güncelleyin."
            return
        }

        devicesListener = AudioDeviceListListener(queue: listenerQueue, listener: listener)
    }

    private static var deviceListAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func readOutputDevices() throws -> [AudioOutputDevice] {
        let deviceIDs = try readDeviceIDs()
        return deviceIDs.compactMap(readPhysicalOutputDevice)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func readDeviceIDs() throws -> [AudioDeviceID] {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var lastStatus: OSStatus = noErr

        // The device list can change between the size query and the data read.
        for _ in 0..<2 {
            var address = deviceListAddress
            var dataSize: UInt32 = 0
            var status = AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &dataSize)
            guard status == noErr else {
                lastStatus = status
                continue
            }

            let elementSize = MemoryLayout<AudioDeviceID>.stride
            guard let deviceCount = AudioHardwarePropertyBounds.elementCount(
                byteCount: Int(dataSize), elementSize: elementSize
            ) else {
                lastStatus = kAudioHardwareBadPropertySizeError
                continue
            }
            guard deviceCount > 0 else { return [] }

            var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
            var actualSize = dataSize
            status = deviceIDs.withUnsafeMutableBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return noErr }
                return AudioObjectGetPropertyData(
                    systemObject,
                    &address,
                    0,
                    nil,
                    &actualSize,
                    baseAddress
                )
            }

            guard status == noErr else {
                lastStatus = status
                continue
            }

            guard actualSize <= dataSize,
                  let actualCount = AudioHardwarePropertyBounds.elementCount(
                    byteCount: Int(actualSize), elementSize: elementSize
                  ) else {
                lastStatus = kAudioHardwareBadPropertySizeError
                continue
            }
            return Array(deviceIDs.prefix(actualCount))
        }

        throw AudioDeviceCatalogError.propertyRead("Ses aygıtı listesi", status: lastStatus)
    }

    private static func readPhysicalOutputDevice(_ deviceID: AudioDeviceID) -> AudioOutputDevice? {
        guard let isAlive = readUInt32(
            deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal
        ), isAlive != 0 else {
            return nil
        }

        guard let transport = readUInt32(
            deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        ), isPhysicalTransport(transport) else {
            return nil
        }

        guard hasOutputChannels(for: deviceID),
              let name = readName(for: deviceID) else {
            return nil
        }

        return AudioOutputDevice(id: deviceID, name: name)
    }

    private static func isPhysicalTransport(_ transport: UInt32) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn,
             kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE,
             kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeAirPlay,
             kAudioDeviceTransportTypeAVB,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return true
        default:
            return false
        }
    }

    private static func readUInt32(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value)
        return status == noErr ? value : nil
    }

    private static func hasOutputChannels(for deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              AudioBufferListBounds.isAllowedAllocationSize(Int(dataSize)) else {
            return false
        }

        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { buffer.deallocate() }

        let allocatedSize = dataSize
        var actualSize = allocatedSize
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &actualSize, buffer) == noErr,
              AudioHardwarePropertyBounds.actualByteCount(actualSize, capacity: allocatedSize) != nil,
              let count = AudioBufferListBounds.validatedBufferCount(
                in: UnsafeRawBufferPointer(start: buffer, count: Int(actualSize))
              ) else {
            return false
        }

        let audioBuffers = UnsafeMutableAudioBufferListPointer(
            buffer.assumingMemoryBound(to: AudioBufferList.self)
        )
        guard audioBuffers.count == count else { return false }
        return audioBuffers.contains { $0.mNumberChannels > 0 }
    }

    private static func readName(for deviceID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var dataSize = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { namePointer in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &dataSize,
                namePointer
            )
        }

        guard status == noErr else { return nil }
        return name as String
    }
}

// Core Audio listener blocks are removed using the same queue used for registration.
// The wrapper is Sendable because its immutable references are only used for removal.
private final class AudioDeviceListListener: @unchecked Sendable {
    private let queue: DispatchQueue
    private let listener: AudioObjectPropertyListenerBlock

    init(queue: DispatchQueue, listener: @escaping AudioObjectPropertyListenerBlock) {
        self.queue = queue
        self.listener = listener
    }

    func remove() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            listener
        )
    }
}

private enum AudioDeviceCatalogError: LocalizedError {
    case propertyRead(String, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case let .propertyRead(property, status):
            return "\(property) okunamadı (Core Audio: \(status))."
        }
    }
}
