import CoreAudio
import Foundation

enum AudioIOProcTeardownResult: Equatable {
    case released
    case deviceUnavailable
    case failed(String)
}

// This state machine is shared by production teardown and the lifecycle harness.
// A failed stop is never treated as a callback barrier. Only a confirmed missing
// device makes its IOProc unreachable without retrying Stop/Destroy on the stale ID.
enum AudioIOProcTeardown {
    static func apply(started: inout Bool, ownsProc: inout Bool,
                      stop: () -> OSStatus, destroy: () -> OSStatus,
                      deviceUnavailable: () -> Bool) -> AudioIOProcTeardownResult {
        guard ownsProc else { return .released }
        if deviceUnavailable() {
            started = false
            ownsProc = false
            return .deviceUnavailable
        }
        if started {
            let status = stop()
            if status == noErr {
                started = false
            } else if isMissingDeviceStatus(status), deviceUnavailable() {
                started = false
                ownsProc = false
                return .deviceUnavailable
            } else {
                return .failed("IO durdurma: \(status)")
            }
        }
        let status = destroy()
        if status == noErr {
            ownsProc = false
            return .released
        }
        if isMissingDeviceStatus(status), deviceUnavailable() {
            started = false
            ownsProc = false
            return .deviceUnavailable
        }
        return .failed("IO silme: \(status)")
    }

    private static func isMissingDeviceStatus(_ status: OSStatus) -> Bool {
        status == kAudioHardwareBadDeviceError || status == kAudioHardwareBadObjectError
    }
}

// Setup/listeners/teardown are confined to the serial control queue. The C bridge
// has one capture producer and two independently clocked physical-output consumers.
final class SystemAudioSession: AudioSessionLifecycle, @unchecked Sendable {
    private struct OutputMap {
        let left: PCMChannel
        let right: PCMChannel
        let isMono: Bool
    }
    private struct PropertyListener {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
        let isDevice: Bool
    }
    private final class DeviceIO {
        let device: AudioDeviceID
        let expectedUID: String?
        var proc: AudioDeviceIOProcID?
        var callbackContext: OpaquePointer?
        var started = false
        var deviceLost = false
        init(_ device: AudioDeviceID, expectedUID: String? = nil) {
            self.device = device
            self.expectedUID = expectedUID
        }
    }
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioDeviceID(kAudioObjectUnknown)
    private var bridge: OpaquePointer?
    private var ios: [DeviceIO] = []
    private var started = false
    private var generation: UInt64 = 0
    private var listeners: [PropertyListener] = []
    private var timer: DispatchSourceTimer?
    private let notificationQueue = DispatchQueue(label: "com.sinkronayz.session-notifications")
    private let queue: DispatchQueue
    private let onFailure: @Sendable (String) -> Void
    private var aggregateStreams: Set<AudioObjectID> = []
    private var polls = 0
    private var lastStats = PCMBridgeStats()
    private(set) var configuration = ""
    private(set) var appliedDelays: AppliedAudioDelays?
    private(set) var appliedEqualizers: AppliedAudioEqualizers?
    private(set) var appliedLowPassFilters: AppliedAudioLowPassFilters?
    // Control-queue diagnostics expose counters only; captured samples are never persisted.
    var statistics: PCMBridgeStats? { bridge.map { PCMBridgeGetStats($0) } }

    init(queue: DispatchQueue, onFailure: @escaping @Sendable (String) -> Void) {
        self.queue = queue
        self.onFailure = onFailure
    }

    func start(firstOutput: AudioDeviceID, secondOutput: AudioDeviceID,
               delays: AudioDelaySettings = AudioDelaySettings(),
               equalizers: AudioOutputEqualizers = AudioOutputEqualizers(),
               lowPassFilters: AudioOutputLowPassFilters = AudioOutputLowPassFilters()) throws {
        precondition(!hasResources)
        try delays.validate()
        try equalizers.validate()
        try lowPassFilters.validate()
        appliedDelays = nil; appliedEqualizers = nil; appliedLowPassFilters = nil; configuration = ""
        generation &+= 1
        guard firstOutput != secondOutput else { throw AudioPathError.unsupported("İki farklı fiziksel çıkış seçin.") }
        let h = AudioHardwareAccess.self
        let outputs = [firstOutput, secondOutput]
        let uids = try outputs.map { try h.uid($0, kAudioDevicePropertyDeviceUID) }
        guard uids[0] != uids[1] else { throw AudioPathError.unsupported("İki farklı fiziksel çıkış seçin.") }
        try validateSelectedOutputs(outputs, expectedUIDs: uids)

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [try h.ownProcess()])
        description.name = "Sinkronayz System Audio"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try h.check(AudioHardwareCreateProcessTap(description, &tap), "Sistem sesi yakalama oluşturma")
        guard tap != kAudioObjectUnknown else { throw AudioPathError.unsupported("Sistem sesi yakalama kimliği oluşturulamadı; yeniden başlatın.") }
        let tapUID = try h.uid(tap, kAudioTapPropertyUID)
        // Capture only: neither physical output is an aggregate member. There is no
        // implicit direct playback, shared physical channel pair, or second capture.
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sinkronayz Capture",
            kAudioAggregateDeviceUIDKey: "com.sinkronayz.session.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]],
            kAudioAggregateDeviceTapAutoStartKey: 0
        ]
        try h.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), "Geçici yakalama aygıtı oluşturma")
        let inputs = try h.ids(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        guard inputs.count == 1,
              try h.ids(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty else {
            throw AudioPathError.unsupported("Yakalama aygıtında yalnızca bir stereo tap girişi bekleniyor.")
        }
        aggregateStreams = Set(inputs)
        let inputFormats = try streamFormats(aggregate, streams: inputs, scope: kAudioObjectPropertyScopeInput)
        let input = inputFormats[0]
        let tapFormat = try h.read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        guard input.mChannelsPerFrame == 2, input.mFormatID == kAudioFormatLinearPCM,
              input.mFormatFlags & kAudioFormatFlagIsFloat != 0, input.mBitsPerChannel == 32,
              input.mSampleRate == tapFormat.mSampleRate else {
            throw AudioPathError.unsupported("Stereo Float32 tap biçimi desteklenmiyor.")
        }
        var outputStreams: [[AudioStreamID]] = []
        var maps: [OutputMap] = []
        var sizes = [try h.read(aggregate, kAudioDevicePropertyBufferFrameSize, UInt32(0))]
        for device in outputs {
            let streams = try h.ids(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            let formats = try streamFormats(device, streams: streams, scope: kAudioObjectPropertyScopeOutput)
            let nominal = try h.read(device, kAudioDevicePropertyNominalSampleRate, Float64(0))
            guard nominal >= 8000, nominal <= 192000, !formats.isEmpty,
                  formats.allSatisfy({ $0.mSampleRate == nominal }) else {
                throw AudioPathError.unsupported("Fiziksel çıkışın akış ve aygıt hızları eşleşmiyor.")
            }
            maps.append(try stereoOutput(for: device, formats: formats, bufferOffset: 0))
            outputStreams.append(streams)
            sizes.append(try h.read(device, kAudioDevicePropertyBufferFrameSize, UInt32(0)))
        }
        guard sizes.allSatisfy({ $0 > 0 && $0 <= 65536 }),
              input.mSampleRate >= 8000, input.mSampleRate <= 192000 else {
            throw AudioPathError.unsupported("Desteklenmeyen örnekleme hızı veya IO tampon boyutu.")
        }
        let sourceBlock = zip(sizes.dropFirst(), maps).map { size, map in
            Double(size) * input.mSampleRate / map.left.format.mSampleRate
        }.max() ?? 0
        // A common jitter reserve, separate from the user-configured additional delay.
        let target = UInt32(max(input.mSampleRate * 0.1, max(sourceBlock, Double(sizes[0])) * 4 + 64))
        let capacity = UInt32(input.mSampleRate * 2)
        guard let b = PCMBridgeCreate(channel(input, bufferOffset: 0, channel: 0),
                                      channel(input, bufferOffset: 0, channel: 1),
                                      maps[0].left, maps[0].right, maps[0].isMono,
                                      maps[1].left, maps[1].right, maps[1].isMono,
                                      capacity, target, sizes.max()!) else {
            throw AudioPathError.unsupported("Bağımsız çıkışlar için PCM tamponu veya örnekleme dönüşümü hazırlanamadı.")
        }
        bridge = b
        // No IOProc exists yet. A failed capacity check remains owned for rollback.
        let preparedDelays = try delays.configure(b, sourceRate: input.mSampleRate,
                                                 firstOutput: firstOutput, secondOutput: secondOutput)
        let preparedEqualizers = try equalizers.configure(b, firstOutput: firstOutput, secondOutput: secondOutput)
        let preparedLowPass = try lowPassFilters.configure(b, firstOutput: firstOutput, secondOutput: secondOutput)
        polls = 0; lastStats = PCMBridgeStats()
        for (index, device) in outputs.enumerated() {
            let io = DeviceIO(device, expectedUID: uids[index]); ios.append(io)
            guard let callbackContext = PCMIOProcContextCreateOutput(b, UInt32(index)) else {
                throw AudioPathError.unsupported("Fiziksel çıkış callback kaynağı oluşturulamadı.")
            }
            io.callbackContext = callbackContext
            try h.check(AudioDeviceCreateIOProcID(device, PCMBridgeGatedOutputIOProc,
                                                 UnsafeMutableRawPointer(callbackContext), &io.proc), "Fiziksel çıkış IO oluşturma")
            try disableInputs(io)
        }
        let capture = DeviceIO(aggregate); ios.append(capture)
        guard let captureContext = PCMIOProcContextCreateCapture(b) else {
            throw AudioPathError.unsupported("Yakalama callback kaynağı oluşturulamadı.")
        }
        capture.callbackContext = captureContext
        try h.check(AudioDeviceCreateIOProcID(aggregate, PCMBridgeGatedCaptureIOProc,
                                             UnsafeMutableRawPointer(captureContext), &capture.proc), "Yakalama IO oluşturma")

        for device in outputs + [aggregate] {
            let selectedUID = outputs.firstIndex(of: device).map { uids[$0] }
            let failureMessage = selectedUID == nil
                ? "Yakalama aygıtı veya biçimi değişti. Ses yolu durduruldu; yeniden başlatın."
                : "Ses aygıtı veya akış biçimi değişti. Ses yolu güvenle durduruldu; yeniden başlatın."
            try observe(device, kAudioDevicePropertyDeviceIsAlive, failureMessage: failureMessage,
                        objectIsDevice: true, disappearedUID: selectedUID)
            try observe(device, kAudioDevicePropertyNominalSampleRate, objectIsDevice: true, disappearedUID: selectedUID)
            try observe(device, kAudioDevicePropertyBufferFrameSize, objectIsDevice: true, disappearedUID: selectedUID)
            try observe(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput,
                        objectIsDevice: true, disappearedUID: selectedUID)
            try observe(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput,
                        objectIsDevice: true, disappearedUID: selectedUID)
        }
        for (index, device) in outputs.enumerated() {
            try observe(device, kAudioDevicePropertyPreferredChannelsForStereo,
                        scope: kAudioObjectPropertyScopeOutput, objectIsDevice: true,
                        disappearedUID: uids[index])
        }
        try observe(tap, kAudioTapPropertyFormat)
        for stream in inputs + outputStreams.flatMap({ $0 }) { try observe(stream, kAudioStreamPropertyVirtualFormat) }
        try validateSelectedOutputs(outputs, expectedUIDs: uids)
        // Consumers start silent; capture starts last, so neither can miss the source origin.
        for io in ios {
            try h.check(AudioDeviceStart(io.device, io.proc), "Ses IO başlatma")
            io.started = true
        }
        started = true
        appliedDelays = preparedDelays
        appliedEqualizers = preparedEqualizers
        appliedLowPassFilters = preparedLowPass
        configuration = "Tap \(Int(input.mSampleRate)) Hz → \(Int(maps[0].left.format.mSampleRate))/\(Int(maps[1].left.format.mSampleRate)) Hz · Bağımsız IO · Stereo SRC"
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkHealth() }
        self.timer = timer; timer.resume()
    }

    // Stream IDs do not identify AudioBufferList slots. Resolve channel order and
    // interleaving against the actual buffer configuration before touching sample memory.
    private func streamFormats(_ device: AudioDeviceID, streams: [AudioStreamID],
                               scope: AudioObjectPropertyScope) throws -> [AudioStreamBasicDescription] {
        let h = AudioHardwareAccess.self
        var expectedStart: UInt32 = 1
        let formats = try streams.map { stream in
            let f = try h.read(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
            let start = try h.read(stream, kAudioStreamPropertyStartingChannel, UInt32(0))
            guard start == expectedStart else { throw AudioPathError.unsupported("HAL akış kanal sırası desteklenmiyor.") }
            expectedStart += f.mChannelsPerFrame
            return f
        }
        let data = try h.snapshot(device, h.address(kAudioDevicePropertyStreamConfiguration, scope))
        let actual: [UInt32] = data.withUnsafeBytes { raw in
            guard raw.count >= MemoryLayout<AudioBufferList>.size, let base = raw.baseAddress else { return [] }
            let list = base.assumingMemoryBound(to: AudioBufferList.self)
            let count = Int(list.pointee.mNumberBuffers)
            guard count <= (raw.count - MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!) / MemoryLayout<AudioBuffer>.size else { return [] }
            return UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list)).map(\.mNumberChannels)
        }
        let expected = formats.flatMap { f in
            f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
                ? [UInt32](repeating: 1, count: Int(f.mChannelsPerFrame)) : [f.mChannelsPerFrame]
        }
        guard actual == expected else { throw AudioPathError.unsupported("HAL tampon ve akış kanal düzenleri eşleşmiyor.") }
        return formats
    }

    private func disableInputs(_ io: DeviceIO) throws {
        let count = try AudioHardwareAccess.ids(io.device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).count
        guard count > 0 else { return }
        let size = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + (count - 1) * MemoryLayout<UInt32>.size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let usage = storage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(io.proc!, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        var property = AudioHardwareAccess.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        try AudioHardwareAccess.check(AudioObjectSetPropertyData(io.device, &property, 0, nil, UInt32(size), storage), "Fiziksel girişleri devre dışı bırakma")
    }

    private func validateSelectedOutputs(_ outputs: [AudioDeviceID], expectedUIDs: [String]) throws {
        guard outputs.count == expectedUIDs.count else {
            throw AudioPathError.unsupported("Seçili çıkış bilgisi değişti. Aygıtları yeniden seçin.")
        }
        for index in outputs.indices {
            let output = outputs[index]
            let alive = try AudioHardwareAccess.read(output, kAudioDevicePropertyDeviceIsAlive, UInt32(0))
            guard alive != 0 else {
                throw AudioPathError.unsupported("Seçili çıkışlardan biri artık bağlı değil.")
            }
            let uid = try AudioHardwareAccess.uid(output, kAudioDevicePropertyDeviceUID)
            guard !uid.isEmpty, uid == expectedUIDs[index] else {
                throw AudioPathError.unsupported("Seçili çıkış kimliği değişti. Aygıtları yeniden seçin.")
            }
            let streams = try AudioHardwareAccess.ids(output, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
            guard !streams.isEmpty else {
                throw AudioPathError.unsupported("Seçili çıkışlardan birinde artık çıkış akışı yok.")
            }
        }
    }

    private func bufferCount(_ format: AudioStreamBasicDescription) -> UInt32 {
        format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? format.mChannelsPerFrame : 1
    }

    private func channel(_ format: AudioStreamBasicDescription, bufferOffset: UInt32, channel: UInt32) -> PCMChannel {
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        return PCMChannel(buffer: bufferOffset + (planar ? channel : 0), channel: channel, format: format)
    }

    private func stereoOutput(for device: AudioDeviceID,
                              formats: [AudioStreamBasicDescription],
                              bufferOffset: UInt32) throws -> OutputMap {
        let channelCount = formats.reduce(UInt32(0)) { $0 + $1.mChannelsPerFrame }
        guard channelCount > 0 else { throw AudioPathError.unsupported("Fiziksel çıkış kanalı bulunamadı.") }
        if channelCount == 1 {
            let mono = try outputChannel(0, formats: formats, bufferOffset: bufferOffset)
            return OutputMap(left: mono, right: mono, isMono: true)
        }
        let stereo = try AudioHardwareAccess.ids(device, kAudioDevicePropertyPreferredChannelsForStereo,
                                                scope: kAudioDevicePropertyScopeOutput)
        guard stereo.count == 2, stereo[0] > 0, stereo[1] > 0,
              stereo[0] <= channelCount, stereo[1] <= channelCount, stereo[0] != stereo[1] else {
            throw AudioPathError.unsupported("Seçili çıkışın tercih edilen sol/sağ kanal düzeni okunamadı.")
        }
        return OutputMap(
            left: try outputChannel(stereo[0] - 1, formats: formats, bufferOffset: bufferOffset),
            right: try outputChannel(stereo[1] - 1, formats: formats, bufferOffset: bufferOffset),
            isMono: false
        )
    }

    private func outputChannel(_ index: UInt32,
                               formats: [AudioStreamBasicDescription],
                               bufferOffset: UInt32) throws -> PCMChannel {
        var remaining = index
        var offset = bufferOffset
        for format in formats {
            if remaining < format.mChannelsPerFrame { return channel(format, bufferOffset: offset, channel: remaining) }
            remaining -= format.mChannelsPerFrame
            offset += bufferCount(format)
        }
        throw AudioPathError.unsupported("Stereo çıkış kanalı eşlenemedi.")
    }

    private func observe(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         failureMessage: String = "Ses aygıtı veya akış biçimi değişti. Ses yolu güvenle durduruldu; yeniden başlatın.",
                         objectIsDevice: Bool = false,
                         disappearedUID: String? = nil) throws {
        var property = AudioHardwareAccess.address(selector, scope)
        let baseline = try AudioHardwareAccess.snapshot(object, property)
        let watchedProperty = property
        let watchedGeneration = generation
        // HAL may synchronously dispatch notifications while publishing/destroying
        // objects. A separate delivery queue avoids waiting on our own control operation.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            // Defer teardown so a listener never removes itself while its HAL callback is active.
            self.queue.async { [weak self] in
                guard let self, self.started, self.generation == watchedGeneration else { return }
                // Drivers can notify without a value change when IO starts. Ignore those events.
                guard (try? AudioHardwareAccess.snapshot(object, watchedProperty)) != baseline else { return }
                if let disappearedUID,
                   Self.isDeviceUnavailable(AudioDeviceID(object), expectedUID: disappearedUID) {
                    self.onFailure("Seçili çıkış bağlantısı kesildi veya kullanılamıyor. Aygıtı yeniden bağlayıp Başlat'ı deneyin.")
                } else {
                    self.onFailure(failureMessage)
                }
            }
        }
        try AudioHardwareAccess.check(AudioObjectAddPropertyListenerBlock(object, &property, notificationQueue, listener), "Ses değişikliği izleyicisi ekleme")
        listeners.append(PropertyListener(object: object, address: property, block: listener, isDevice: objectIsDevice))
    }

    private func checkHealth() {
        guard started, let bridge else { return }
        let s = PCMBridgeGetStats(bridge)
        polls += 1
        defer { lastStats = s }
        if polls >= 3 && (s.callbacks == lastStats.callbacks || s.inputFrames == lastStats.inputFrames ||
                         s.firstCallbacks == lastStats.firstCallbacks || s.secondCallbacks == lastStats.secondCallbacks ||
                         s.firstFrames == lastStats.firstFrames || s.secondFrames == lastStats.secondFrames) {
            onFailure("Yakalama veya fiziksel çıkış IO verisi alınamıyor. Sistem Ses Kaydı iznini ve aygıtları kontrol edin.")
        } else if s.invalidBuffers > lastStats.invalidBuffers || s.overflowFrames > lastStats.overflowFrames ||
                    s.underrunFrames > lastStats.underrunFrames {
            onFailure("PCM tamponu veya aygıt biçimi kararsız. Ses yolu güvenle durduruldu; yeniden başlatın.")
        }
    }

    @discardableResult
    func stop() -> [String] {
        timer?.cancel(); timer = nil
        started = false
        appliedDelays = nil; appliedEqualizers = nil; appliedLowPassFilters = nil; configuration = ""
        generation &+= 1
        if let bridge { PCMBridgeSetRenderingEnabled(bridge, false) }
        for io in ios {
            if let context = io.callbackContext { PCMIOProcContextDisable(context) }
        }
        var errors: [String] = []
        func record(_ status: OSStatus, _ operation: String, objectUnavailable: Bool = false) -> Bool {
            if status == noErr ||
                (objectUnavailable && (status == kAudioHardwareBadDeviceError || status == kAudioHardwareBadObjectError)) {
                return true
            }
            errors.append("\(operation): \(status)"); return false
        }
        // The bridge is gated before any HAL call. A missing device can make its IOProc
        // identifier permanently unusable; retain an inert callback tombstone instead
        // of retrying Stop/Destroy with that stale identifier.
        for io in ios.reversed() {
            guard let proc = io.proc else { continue }
            var ownsProc = true
            switch AudioIOProcTeardown.apply(
                started: &io.started,
                ownsProc: &ownsProc,
                stop: { AudioDeviceStop(io.device, proc) },
                destroy: { AudioDeviceDestroyIOProcID(io.device, proc) },
                deviceUnavailable: { Self.isDeviceUnavailable(io.device, expectedUID: io.expectedUID) }
            ) {
            case .released:
                io.proc = nil
            case .deviceUnavailable:
                io.proc = nil
                io.started = false
                io.deviceLost = true
            case let .failed(message):
                errors.append(message)
            }
        }

        // AudioDeviceStop failure is not a callback barrier. Wait only on this
        // non-realtime control queue; if callbacks do not quiesce, keep every context
        // and the shared bridge owned for a later explicit Stop retry.
        let callbacksQuiescent = waitForCallbacksToQuiesce()
        var contextsDetached = callbacksQuiescent
        if callbacksQuiescent {
            for io in ios {
                if let context = io.callbackContext,
                   !PCMIOProcContextDetachBridge(context) {
                    contextsDetached = false
                }
            }
        }
        if contextsDetached {
            for io in ios {
                guard let context = io.callbackContext else { continue }
                if io.deviceLost {
                    // HAL may still possess client data for a removed device. Keep a
                    // tiny disabled context reachable for the remainder of the process.
                    PCMIOProcContextRetainTombstone(context)
                } else if io.proc == nil {
                    PCMIOProcContextDestroy(context)
                }
                if io.deviceLost || io.proc == nil { io.callbackContext = nil }
            }
            if let bridge { PCMBridgeDestroy(bridge); self.bridge = nil }
        } else {
            errors.append("Ses callback'leri kapanmadı; PCM kaynakları güvenlik için tutuluyor. Durdur'u yeniden deneyin.")
        }
        ios.removeAll { $0.proc == nil && $0.callbackContext == nil }

        listeners = listeners.filter { entry in
            var address = entry.address
            let status = AudioObjectRemovePropertyListenerBlock(entry.object, &address, notificationQueue, entry.block)
            if record(status, "İzleyici kaldırma", objectUnavailable: Self.isObjectUnavailable(
                entry.object, property: address, isDevice: entry.isDevice
            )) {
                return false
            }
            return true
        }

        if aggregate != kAudioObjectUnknown, !ios.contains(where: { $0.device == aggregate }) {
            let aggregateID = aggregate
            if Self.isDeviceUnavailable(aggregateID) ||
                record(AudioHardwareDestroyAggregateDevice(aggregateID), "Geçici aygıt silme",
                       objectUnavailable: Self.isDeviceUnavailable(aggregateID)) {
                listeners.removeAll { $0.object == aggregateID || aggregateStreams.contains($0.object) }
                aggregateStreams.removeAll(); aggregate = AudioDeviceID(kAudioObjectUnknown)
            }
        }
        // Failed capture teardown must still release direct-source muting.
        if tap != kAudioObjectUnknown {
            let tapID = tap
            let tapDescriptionAddress = AudioHardwareAccess.address(kAudioTapPropertyDescription)
            let tapUnavailable = Self.isObjectUnavailable(tapID, property: tapDescriptionAddress, isDevice: false)
            var tapRemoved = tapUnavailable
            if aggregate == kAudioObjectUnknown, !tapUnavailable {
                tapRemoved = record(AudioHardwareDestroyProcessTap(tapID), "Tap silme",
                                    objectUnavailable: Self.isObjectUnavailable(
                                        tapID, property: tapDescriptionAddress, isDevice: false
                                    ))
            }
            if tapRemoved {
                listeners.removeAll { $0.object == tapID }
                tap = AudioObjectID(kAudioObjectUnknown)
            } else {
                // A failed tap/aggregate release must not leave the source muted.
                do {
                    let description = try AudioHardwareAccess.read(tapID, kAudioTapPropertyDescription, CATapDescription())
                    description.muteBehavior = .unmuted
                    var address = tapDescriptionAddress
                    var value = description
                    _ = withUnsafePointer(to: &value) {
                        record(AudioObjectSetPropertyData(tapID, &address, 0, nil,
                                                          UInt32(MemoryLayout<CATapDescription>.size), $0),
                               "Kaynak sesini geri açma",
                               objectUnavailable: Self.isObjectUnavailable(tapID, property: tapDescriptionAddress, isDevice: false))
                    }
                } catch { errors.append("Kaynak sesini geri açma: \(error.localizedDescription)") }
            }
        }
        return errors
    }

    private func waitForCallbacksToQuiesce() -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 250_000_000
        while true {
            let active = ios.contains { io in
                guard let context = io.callbackContext else { return false }
                return PCMIOProcContextInFlight(context) != 0
            }
            if !active { return true }
            if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    private static func isDeviceUnavailable(_ device: AudioDeviceID, expectedUID: String? = nil) -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let devices = try? AudioHardwareAccess.ids(system, kAudioHardwarePropertyDevices) else { return false }
        guard devices.contains(AudioObjectID(device)) else { return true }
        do {
            guard try AudioHardwareAccess.read(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 0 else { return true }
            if let expectedUID {
                let currentUID = try AudioHardwareAccess.uid(device, kAudioDevicePropertyDeviceUID)
                return currentUID != expectedUID
            }
            return false
        } catch let AudioPathError.status(_, status) {
            return status == kAudioHardwareBadDeviceError || status == kAudioHardwareBadObjectError
        } catch {
            return false
        }
    }

    private static func isObjectUnavailable(_ object: AudioObjectID,
                                           property: AudioObjectPropertyAddress,
                                           isDevice: Bool) -> Bool {
        if isDevice { return isDeviceUnavailable(AudioDeviceID(object)) }
        var property = property
        return !AudioObjectHasProperty(object, &property)
    }

    var hasResources: Bool {
        tap != kAudioObjectUnknown || aggregate != kAudioObjectUnknown || bridge != nil || !ios.isEmpty || !listeners.isEmpty
    }
}
