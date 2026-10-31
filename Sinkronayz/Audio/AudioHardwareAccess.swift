import CoreAudio
import Foundation

enum AudioPathError: LocalizedError {
    case status(String, OSStatus)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case let .status(operation, status):
            return "\(operation) başarısız (Core Audio: \(status)). Sistem Ses Kaydı iznini ve aygıt bağlantısını kontrol edin."
        case let .unsupported(reason): return reason
        }
    }
}

enum AudioHardwarePropertyBounds {
    static let maximumByteCount = 1 << 20

    static func elementCount(byteCount: Int, elementSize: Int) -> Int? {
        guard byteCount >= 0, byteCount <= maximumByteCount,
              elementSize > 0, byteCount % elementSize == 0 else { return nil }
        return byteCount / elementSize
    }

    static func actualByteCount(_ actualSize: UInt32, capacity: UInt32) -> Int? {
        guard actualSize <= capacity, Int(actualSize) <= maximumByteCount else { return nil }
        return Int(actualSize)
    }
}

enum AudioHardwareAccess {
    static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw AudioPathError.status(operation, status) }
    }

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ initial: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
        var value = initial
        var property = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        try withUnsafeMutablePointer(to: &value) {
            try check(AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0), "Ses özelliğini okuma")
        }
        return value
    }

    static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
        var property = address(selector, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size), "Ses akışı boyutunu okuma")
        guard size > 0 else { return [] }
        let elementSize = MemoryLayout<AudioObjectID>.stride
        guard let elementCount = AudioHardwarePropertyBounds.elementCount(
            byteCount: Int(size), elementSize: elementSize
        ) else {
            throw AudioPathError.unsupported("Ses akışı listesi boyutu geçersiz veya desteklenen sınırın dışında.")
        }
        var values = [AudioObjectID](repeating: 0, count: elementCount)
        var actualSize = size
        try values.withUnsafeMutableBytes {
            try check(AudioObjectGetPropertyData(object, &property, 0, nil, &actualSize, $0.baseAddress!), "Ses akışlarını okuma")
        }
        guard let actualByteCount = AudioHardwarePropertyBounds.actualByteCount(actualSize, capacity: size),
              let actualCount = AudioHardwarePropertyBounds.elementCount(
                byteCount: actualByteCount, elementSize: elementSize
              ) else {
            throw AudioPathError.unsupported("Ses akışı listesi dönen boyutu geçersiz.")
        }
        return Array(values.prefix(actualCount))
    }

    static func uid(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        let value = try read(object, selector, "" as CFString)
        return value as String
    }

    // Used only by control-queue listeners; never queried from the audio callback.
    static func snapshot(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> Data {
        var address = address
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size), "Ses özelliği boyutunu okuma")
        guard Int(size) <= AudioHardwarePropertyBounds.maximumByteCount else {
            throw AudioPathError.unsupported("Ses özelliği boyutu desteklenen sınırın dışında.")
        }
        var data = Data(count: Int(size))
        var actualSize = size
        if size > 0 {
            try data.withUnsafeMutableBytes {
                try check(AudioObjectGetPropertyData(object, &address, 0, nil, &actualSize, $0.baseAddress!), "Ses değişikliğini okuma")
            }
        }
        guard let actualByteCount = AudioHardwarePropertyBounds.actualByteCount(actualSize, capacity: size) else {
            throw AudioPathError.unsupported("Ses özelliği dönen boyutu geçersiz.")
        }
        data.count = actualByteCount
        return data
    }

    static func ownProcess() throws -> AudioObjectID {
        var pid = getpid()
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property,
                                            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process), "Uygulama ses sürecini bulma")
        guard process != kAudioObjectUnknown else {
            throw AudioPathError.unsupported("Geri beslemeyi önlemek için Sinkronayz ses süreci bulunamadı.")
        }
        return process
    }
}
