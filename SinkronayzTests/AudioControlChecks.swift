import Combine
import CoreAudio
import Foundation

// No tap/capture is started by this check. It inspects the actual selected-device contract
// and exercises the engine session's early failure and idempotent cleanup paths.
@main
struct AudioControlChecks {
    @MainActor
    static func main() async throws {
        checkAudioBufferListBounds()
        checkDeviceCatalog()
        let queue = DispatchQueue(label: "com.sinkronayz.audio-check")
        let session = SystemAudioSession(queue: queue) { _ in assertionFailure("Unexpected IO callback") }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let output = try AudioHardwareAccess.read(system, kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
        for _ in 0..<2 {
            do {
                try queue.sync { try session.start(firstOutput: output, secondOutput: output) }
                fatalError("Identical physical outputs must fail")
            } catch { print("Identical-output start rejected: \(error.localizedDescription)") }
            let firstStop = queue.sync { session.stop() }
            let secondStop = queue.sync { session.stop() }
            precondition(firstStop.isEmpty && secondStop.isEmpty && !session.hasResources)
        }
        let hardware = AudioHardwareAccess.self
        let rate = try hardware.read(output, kAudioDevicePropertyNominalSampleRate, Float64(0))
        let frames = try hardware.read(output, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        let streamConfiguration = try hardware.snapshot(
            output,
            hardware.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        )
        precondition(streamConfiguration.withUnsafeBytes {
            AudioBufferListBounds.validatedBufferCount(in: $0) != nil
        })
        let stereo = try hardware.ids(output, kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput)
        let inputs = try hardware.ids(output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        let outputs = try hardware.ids(output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        print("HAL output=\(output), rate=\(rate), frames=\(frames), stereo=\(stereo), inputStreams=\(inputs.count)")
        precondition(rate > 0 && frames > 0 && !outputs.isEmpty)
        for stream in outputs {
            let f = try hardware.read(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
            precondition(PCMChannelIsSupported(PCMChannel(buffer: 0, channel: 0, format: f)))
            print("HAL output stream=\(stream), channels=\(f.mChannelsPerFrame), rate=\(f.mSampleRate), bits=\(f.mBitsPerChannel), flags=\(f.mFormatFlags)")
        }
        checkOutputSelectionLogic()
        checkIOProcTeardownPolicy()
        try checkWorkerStartupRollback()
        try checkWorkerDeviceLossAndRepeatedStop()
        try checkSwiftPCMDelayMapping()
        try checkSwiftPCMEqualizerMapping()
        try checkSwiftPCMLowPassMapping()
        try await checkEngineDelays()
        try await checkEngineEqualizers()
        checkVolumeFollow()
        checkVolumeFollowMuteBugRepro()
        checkVolumeFollowEdgeCases()
        try await checkEngineVolumeFollow()
        try await checkEngineVolumeFollowStateAndUI()
        try await checkEngineLowPass()
        try await checkContinuousSliderInteractions()
        checkDetachedFocusMonitorLifecycle()
        try await checkFocusCommitCoordination()
        try await checkPreciseDelayInput()
        try await checkDelayInteractions()
        try await checkEqualizerInteractions()
        try await checkLowPassInteractions()
        print("AudioControlChecks: PASS (live HAL format, stale/reconnected selection, injected HAL teardown statuses, rollback, device-loss cleanup, repeated stop; no capture)")
    }

    @MainActor
    private static func checkDeviceCatalog() {
        let catalog = AudioOutputDeviceCatalog()
        precondition(catalog.errorDescription == nil)
        precondition(catalog.devices.allSatisfy { !$0.name.isEmpty })
        print("Live physical output catalog: \(catalog.devices.map(\.name))")
    }

    private static func checkAudioBufferListBounds() {
        let listSize = MemoryLayout<AudioBufferList>.size
        let countOffset = MemoryLayout<AudioBufferList>.offset(of: \.mNumberBuffers)!
        let idSize = MemoryLayout<AudioObjectID>.stride
        precondition(AudioHardwarePropertyBounds.elementCount(byteCount: 0, elementSize: idSize) == 0)
        precondition(AudioHardwarePropertyBounds.elementCount(byteCount: idSize * 2, elementSize: idSize) == 2)
        precondition(AudioHardwarePropertyBounds.elementCount(byteCount: idSize + 1, elementSize: idSize) == nil)
        precondition(AudioHardwarePropertyBounds.elementCount(
            byteCount: AudioHardwarePropertyBounds.maximumByteCount + 1, elementSize: idSize
        ) == nil)
        precondition(AudioHardwarePropertyBounds.actualByteCount(4, capacity: 8) == 4)
        precondition(AudioHardwarePropertyBounds.actualByteCount(9, capacity: 8) == nil)
        precondition(!AudioBufferListBounds.isAllowedAllocationSize(listSize - 1))
        precondition(AudioBufferListBounds.isAllowedAllocationSize(listSize))
        precondition(!AudioBufferListBounds.isAllowedAllocationSize(AudioBufferListBounds.maximumByteCount + 1))

        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: listSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: listSize)
        storage.storeBytes(of: UInt32(1), toByteOffset: countOffset, as: UInt32.self)
        let validList = UnsafeRawBufferPointer(start: storage, count: listSize)
        precondition(AudioBufferListBounds.validatedBufferCount(in: validList) == 1)

        storage.storeBytes(of: UInt32(0), toByteOffset: countOffset, as: UInt32.self)
        precondition(AudioBufferListBounds.validatedBufferCount(in: validList) == 0)
        storage.storeBytes(of: UInt32(2), toByteOffset: countOffset, as: UInt32.self)
        precondition(AudioBufferListBounds.validatedBufferCount(in: validList) == nil)
        storage.storeBytes(of: UInt32.max, toByteOffset: countOffset, as: UInt32.self)
        precondition(AudioBufferListBounds.validatedBufferCount(in: validList) == nil)
        print("HAL property bounds: PASS (size caps, aligned array lengths, returned sizes, valid/empty/malformed AudioBufferLists)")
    }

    private static func checkOutputSelectionLogic() {
        let first = AudioDeviceID(101)
        let second = AudioDeviceID(202)
        precondition(AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: first, second: second, available: [first, second]
        ))
        precondition(!AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: first, second: first, available: [first, second]
        ))
        precondition(!AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: first, second: nil, available: [first, second]
        ))
        precondition(!AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: first, second: second, available: [first]
        ))
        let reconnectedID = AudioDeviceID(505)
        precondition(!AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: first, second: second, available: [first, reconnectedID]
        ))
        precondition(AudioOutputSelection.containsTwoDistinctAvailableOutputs(
            first: reconnectedID, second: second, available: [second, reconnectedID]
        ))
    }

    private static func checkIOProcTeardownPolicy() {
        var stopCalls = 0, destroyCalls = 0
        var started = true, ownsProc = true
        var availability = [false, true]
        var result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return kAudioHardwareBadDeviceError },
            destroy: { destroyCalls += 1; return kAudioHardwareBadDeviceError },
            deviceUnavailable: { availability.isEmpty ? true : availability.removeFirst() }
        )
        precondition(result == .deviceUnavailable && !started && !ownsProc)
        precondition(stopCalls == 1 && destroyCalls == 0) // !dev Stop must not be followed by stale Destroy.

        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return noErr },
            destroy: { destroyCalls += 1; return noErr },
            deviceUnavailable: { true }
        )
        precondition(result == .released && stopCalls == 1 && destroyCalls == 0) // Repeated Stop is idempotent.

        // A still-live identifier makes !dev a visible, retryable cleanup failure.
        started = true; ownsProc = true; stopCalls = 0; destroyCalls = 0
        availability = [false, false]
        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return kAudioHardwareBadDeviceError },
            destroy: { destroyCalls += 1; return noErr },
            deviceUnavailable: { availability.removeFirst() }
        )
        precondition(result == .failed("IO durdurma: \(kAudioHardwareBadDeviceError)"))
        precondition(started && ownsProc && stopCalls == 1 && destroyCalls == 0)
        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return noErr },
            destroy: { destroyCalls += 1; return noErr },
            deviceUnavailable: { true }
        )
        precondition(result == .deviceUnavailable && !started && !ownsProc)
        precondition(stopCalls == 1 && destroyCalls == 0)

        // Destroy can independently discover disappearance after a successful Stop.
        started = true; ownsProc = true; stopCalls = 0; destroyCalls = 0
        availability = [false, true]
        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return noErr },
            destroy: { destroyCalls += 1; return kAudioHardwareBadDeviceError },
            deviceUnavailable: { availability.removeFirst() }
        )
        precondition(result == .deviceUnavailable && !started && !ownsProc)
        precondition(stopCalls == 1 && destroyCalls == 1)

        // A HAL ID reused by a reconnected device is not the original session target.
        started = true; ownsProc = true; stopCalls = 0; destroyCalls = 0
        let originalUID = "grundig-session-old-uid"
        let reconnectedUID = "grundig-session-new-uid"
        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return noErr },
            destroy: { destroyCalls += 1; return noErr },
            deviceUnavailable: { originalUID != reconnectedUID }
        )
        precondition(result == .deviceUnavailable && !started && !ownsProc)
        precondition(stopCalls == 0 && destroyCalls == 0)

        // An unrelated Destroy error preserves ownership; the next pass retries only Destroy.
        started = true; ownsProc = true; stopCalls = 0; destroyCalls = 0
        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return noErr },
            destroy: { destroyCalls += 1; return OSStatus(-50) },
            deviceUnavailable: { false }
        )
        precondition(result == .failed("IO silme: -50") && !started && ownsProc)
        result = AudioIOProcTeardown.apply(
            started: &started, ownsProc: &ownsProc,
            stop: { stopCalls += 1; return noErr },
            destroy: { destroyCalls += 1; return noErr },
            deviceUnavailable: { false }
        )
        precondition(result == .released && stopCalls == 1 && destroyCalls == 2 && !ownsProc)

        // One disappeared path does not prevent the surviving output/capture paths from stopping.
        var pathStates = [(started: true, owns: true), (started: true, owns: true), (started: true, owns: true)]
        let pathResults = pathStates.indices.map { index -> AudioIOProcTeardownResult in
            var path = pathStates[index]
            let result = AudioIOProcTeardown.apply(
                started: &path.started, ownsProc: &path.owns,
                stop: { index == 0 ? kAudioHardwareBadDeviceError : noErr },
                destroy: { noErr },
                deviceUnavailable: { index == 0 }
            )
            pathStates[index] = path
            return result
        }
        precondition(pathResults == [.deviceUnavailable, .released, .released])
        precondition(pathStates.allSatisfy { !$0.started && !$0.owns })
        print("IOProc teardown policy: PASS (!dev Stop/Destroy, stale-ID suppression, retryable errors, idempotency, survivor cleanup)")
    }

    private static func checkWorkerStartupRollback() throws {
        let sessionBox = TestSessionBox()
        let worker = AudioEngineWorker { queue, failureHandler in
            let session = FakeAudioSession(queue: queue, failureHandler: failureHandler, failsDuringStart: true,
                                           cleanupFailuresRemaining: 1)
            sessionBox.session = session
            return session
        }
        let completion = TestResultBox<Result<AudioSessionConfiguration, Error>>()
        worker.start(firstOutput: AudioDeviceID(101), secondOutput: AudioDeviceID(202)) {
            completion.store($0)
        }
        let result = try completion.wait()
        guard case .failure = result else { throw TestFailure.expectedStartupFailure }
        guard let session = sessionBox.session else { throw TestFailure.sessionNotCreated }
        precondition(session.receivedOutputs == [AudioDeviceID(101), AudioDeviceID(202)])
        precondition(session.hasResources && session.stopCalls == 1)

        let cleanup = TestResultBox<[String]>()
        worker.stop { cleanup.store($0) }
        let cleanupErrors = try cleanup.wait()
        precondition(cleanupErrors.isEmpty)
        precondition(!session.hasResources && session.stopCalls == 2)

        let repeatedCleanup = TestResultBox<[String]>()
        worker.stop { repeatedCleanup.store($0) }
        let repeatedCleanupErrors = try repeatedCleanup.wait()
        precondition(repeatedCleanupErrors.isEmpty)
        precondition(session.stopCalls == 2)
    }

    private static func checkWorkerDeviceLossAndRepeatedStop() throws {
        let sessionBox = TestSessionBox()
        let worker = AudioEngineWorker { queue, failureHandler in
            let session = FakeAudioSession(queue: queue, failureHandler: failureHandler)
            sessionBox.session = session
            return session
        }
        let started = TestResultBox<Result<AudioSessionConfiguration, Error>>()
        worker.start(firstOutput: AudioDeviceID(303), secondOutput: AudioDeviceID(404)) {
            started.store($0)
        }
        guard case let .success(configuration) = try started.wait(), configuration.description == "test dual session" else {
            throw TestFailure.expectedSuccessfulStart
        }
        guard let session = sessionBox.session else { throw TestFailure.sessionNotCreated }
        precondition(session.hasResources && session.receivedOutputs == [AudioDeviceID(303), AudioDeviceID(404)])

        session.simulateDeviceLoss()
        let result = try started.wait()
        guard case .failure = result else { throw TestFailure.expectedDeviceLossFailure }
        precondition(!session.hasResources && session.stopCalls == 1)

        let cleanup = TestResultBox<[String]>()
        worker.stop { cleanup.store($0) }
        let cleanupErrors = try cleanup.wait()
        precondition(cleanupErrors.isEmpty)
        precondition(session.stopCalls == 1)
    }

    private static func checkSwiftPCMDelayMapping() throws {
        for rate in [44100.0, 48000.0] {
            var format = AudioStreamBasicDescription()
            format.mSampleRate = rate; format.mFormatID = kAudioFormatLinearPCM
            format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            format.mChannelsPerFrame = 2; format.mBitsPerChannel = 32; format.mFramesPerPacket = 1
            format.mBytesPerFrame = 8; format.mBytesPerPacket = 8
            let left = PCMChannel(buffer: 0, channel: 0, format: format)
            let right = PCMChannel(buffer: 0, channel: 1, format: format)
            let bridge = PCMBridgeCreate(left, right, left, right, false, left, right, false,
                                         UInt32(rate * 2), UInt32(rate / 10), 512)!
            defer { PCMBridgeDestroy(bridge) }
            let applied = try AudioDelaySettings(firstMilliseconds: 5, secondMilliseconds: 0)
                .configure(bridge, sourceRate: rate, firstOutput: 101, secondOutput: 202)
            precondition(applied.firstFrames == (rate == 44100 ? 221 : 240) && applied.secondFrames == 0)
            precondition(applied.firstOutput == 101 && applied.secondOutput == 202)
            precondition(abs(applied.firstMilliseconds - 5) <= 500 / rate + 1e-12)
            var samples = [Float](repeating: 0, count: 1024)
            var timestamp = AudioTimeStamp(), empty = AudioBufferList()
            for block in 0..<11 {
                samples[600] = block == 0 ? 1 : 0; samples[601] = block == 0 ? -0.5 : 0
                samples.withUnsafeMutableBytes { raw in
                    var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 4096, mData: raw.baseAddress))
                    precondition(PCMBridgeCaptureIOProc(0, &timestamp, &input, &timestamp, &empty, &timestamp, UnsafeMutableRawPointer(bridge)) == noErr)
                }
            }
            for index in UInt32(0)...1 {
                samples.withUnsafeMutableBytes { raw in
                    var output = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 4096, mData: raw.baseAddress))
                    precondition(PCMBridgeOutputIOProc(0, &timestamp, &empty, &timestamp, &output, &timestamp,
                                                      PCMBridgeOutputContext(bridge, index)) == noErr)
                }
                let peak = (0..<512).max { abs(samples[$0 * 2]) < abs(samples[$1 * 2]) }!
                precondition(peak == 236 + (index == 0 ? Int(applied.firstFrames) : 0))
                precondition(samples[peak * 2] > 0.85 && abs(samples[peak * 2 + 1] + samples[peak * 2] * 0.5) < 1e-6)
            }
        }
    }

    // Production Swift configuration -> C SRC/EQ -> actual PCM samples. Different
    // destination rates also catch accidentally preparing both slots at one rate.
    private static func equalizerPCM(_ settings: AudioOutputEqualizers, frequency: Double,
                                     amplitude: Double = 0.05, firstMono: Bool = false,
                                     lowPass: AudioOutputLowPassFilters = AudioOutputLowPassFilters()) throws -> [[Float]] {
        func channel(_ rate: Double, _ index: UInt32, channels: UInt32 = 2) -> PCMChannel {
            let format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: channels * 4, mFramesPerPacket: 1, mBytesPerFrame: channels * 4,
                mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
            return PCMChannel(buffer: 0, channel: index, format: format)
        }
        let firstChannels: UInt32 = firstMono ? 1 : 2
        let bridge = PCMBridgeCreate(channel(48000, 0), channel(48000, 1),
            channel(44100, 0, channels: firstChannels), channel(44100, firstMono ? 0 : 1, channels: firstChannels),
            firstMono, channel(48000, 0), channel(48000, 1), false,
            96000, 4800, 512)!
        defer { PCMBridgeDestroy(bridge) }
        let applied = try settings.configure(bridge, firstOutput: 101, secondOutput: 202)
        precondition(applied.requested == settings && applied.firstOutput == 101 && applied.secondOutput == 202)
        let appliedLP = try lowPass.configure(bridge, firstOutput: 101, secondOutput: 202)
        precondition(appliedLP.requested == lowPass && appliedLP.firstOutput == 101 && appliedLP.secondOutput == 202)
        var stored = PCMLowPassSettings()
        precondition(PCMBridgeGetLowPassSettings(bridge, 0, &stored) && stored.enabled == lowPass.first.enabled && stored.cutoffHz == lowPass.first.cutoffHz)
        precondition(PCMBridgeGetLowPassSettings(bridge, 1, &stored) && stored.enabled == lowPass.second.enabled && stored.cutoffHz == lowPass.second.cutoffHz)
        var result = [[Float](), [Float]()]
        var timestamp = AudioTimeStamp(), empty = AudioBufferList()
        for block in 0..<100 {
            var input = [Float](repeating: 0, count: 960)
            for frame in 0..<480 {
                input[frame * 2] = Float(amplitude * sin(2 * .pi * frequency * Double(block * 480 + frame) / 48000))
                input[frame * 2 + 1] = -input[frame * 2] * 0.5
            }
            input.withUnsafeMutableBytes { raw in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                precondition(PCMBridgeCaptureIOProc(0, &timestamp, &buffers, &timestamp, &empty,
                    &timestamp, UnsafeMutableRawPointer(bridge)) == noErr)
            }
            for index in 0...1 {
                let channels: UInt32 = index == 0 ? firstChannels : 2
                var output = [Float](repeating: 0, count: (index == 0 ? 441 : 480) * Int(channels))
                output.withUnsafeMutableBytes { raw in
                    var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: channels, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                    precondition(PCMBridgeOutputIOProc(0, &timestamp, &empty, &timestamp, &buffers,
                        &timestamp, PCMBridgeOutputContext(bridge, UInt32(index))) == noErr)
                }
                if block >= 50 { result[index].append(contentsOf: output) }
            }
        }
        let stats = PCMBridgeGetStats(bridge)
        precondition(stats.invalidBuffers == 0 && stats.overflowFrames == 0 && stats.underrunFrames == 0)
        return result
    }

    private static func checkSwiftPCMEqualizerMapping() throws {
        func rms(_ samples: [Float]) -> Double {
            sqrt(stride(from: 0, to: samples.count, by: 2).reduce(0.0) { $0 + pow(Double(samples[$1]), 2) }
                 / Double(samples.count / 2))
        }
        for (band, frequency) in [40.0, 1000.0, 16000.0].enumerated() {
            let base = try equalizerPCM(AudioOutputEqualizers(), frequency: frequency)
            let flat = try equalizerPCM(AudioOutputEqualizers(first: .flat, second: .flat), frequency: frequency)
            let bypass = AudioEqualizerSettings(enabled: false, bassDB: 6, midDB: -12, trebleDB: -12)
            let disabled = try equalizerPCM(AudioOutputEqualizers(first: bypass, second: bypass), frequency: frequency)
            precondition(base == flat && base == disabled)
            var boost = AudioEqualizerSettings(enabled: true), cut = boost
            let key: WritableKeyPath<AudioEqualizerSettings, Double> = [\.bassDB, \.midDB, \.trebleDB][band]
            let range = [AudioEqualizerSettings.bassRange, AudioEqualizerSettings.midRange, AudioEqualizerSettings.trebleRange][band]
            boost[keyPath: key] = range.upperBound; cut[keyPath: key] = range.lowerBound
            for swapped in [false, true] {
                let pcm = try equalizerPCM(AudioOutputEqualizers(first: swapped ? cut : boost,
                    second: swapped ? boost : cut), frequency: frequency)
                for index in 0...1 {
                    let ratio = rms(pcm[index]) / rms(base[index])
                    precondition((index == 0) != swapped ? ratio > 1.65 : (ratio > 0.2 && ratio < (band == 0 ? 0.61 : 0.34)))
                    for frame in stride(from: 0, to: pcm[index].count, by: 2) {
                        precondition(pcm[index][frame].isFinite)
                        precondition(abs(pcm[index][frame + 1] + pcm[index][frame] * 0.5) < 1e-6)
                    }
                }
            }
        }
        let boosted = AudioEqualizerSettings(enabled: true, bassDB: 6, midDB: 6, trebleDB: 6)
        let stereo = try equalizerPCM(AudioOutputEqualizers(first: boosted, second: .flat), frequency: 1000)
        let mono = try equalizerPCM(AudioOutputEqualizers(first: boosted, second: .flat), frequency: 1000, firstMono: true)
        precondition(mono[1] == stereo[1]) // Changing one layout never changes the other output.
        precondition(mono[0].count * 2 == stereo[0].count)
        for frame in mono[0].indices {
            precondition(mono[0][frame] == (stereo[0][frame * 2] + stereo[0][frame * 2 + 1]) * 0.5)
        }
        let clipped = try equalizerPCM(AudioOutputEqualizers(first: boosted, second: boosted), frequency: 1000, amplitude: 0.8)
        for output in clipped {
            precondition(output.allSatisfy { $0.isFinite && abs($0) <= 1 })
            precondition(output.contains { abs($0) == 1 }) // Actual hard clipping, not a distortion-free limiter.
        }
        print("Swift EQ PCM: PASS (all bands to both mixed-rate outputs, exact bypass/Flat, stereo isolation, post-EQ mono fold-down, bounded hard clipping)")
    }

    private static func checkSwiftPCMLowPassMapping() throws {
        let eq = AudioOutputEqualizers(first: .flat, second: AudioEqualizerSettings(enabled: true, midDB: 3))
        let base = try equalizerPCM(eq, frequency: 1000)
        let disabled = AudioOutputLowPassFilters(first: AudioLowPassSettings(cutoffHz: 60),
                                                 second: AudioLowPassSettings(cutoffHz: 400))
        let bypassed = try equalizerPCM(eq, frequency: 1000, lowPass: disabled)
        precondition(bypassed == base)
        for first in [true, false] {
            var settings = disabled
            if first { settings.first.enabled = true } else { settings.second.enabled = true }
            let filtered = try equalizerPCM(eq, frequency: 1000, lowPass: settings)
            let active = first ? 0 : 1, other = 1 - active
            precondition(filtered[other] == base[other])
            let energy = filtered[active].reduce(0.0) { $0 + Double($1 * $1) }
            let baseline = base[active].reduce(0.0) { $0 + Double($1 * $1) }
            precondition(energy < baseline * 0.01)
        }
        print("Swift low-pass PCM: PASS (mixed-rate mapping, disabled transparency, EQ coexistence, independent filtering)")
    }

    @MainActor
    private static func checkEngineLowPass() async throws {
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { engine.shutdown() }
        precondition(engine.requestedLowPassFilters == AudioOutputLowPassFilters())
        for cutoff in [60.0, 150, 400] { try AudioLowPassSettings(cutoffHz: cutoff).validate() }
        for cutoff in [59.0, 401, 61, 150.1, 150.0.nextUp, .nan, .infinity, -.infinity] {
            for enabled in [false, true] {
                do { try engine.setFirstLowPass(AudioLowPassSettings(enabled: enabled, cutoffHz: cutoff)); preconditionFailure("Invalid low-pass accepted") }
                catch { precondition(engine.requestedLowPassFilters == AudioOutputLowPassFilters()) }
            }
        }
        let first = AudioLowPassSettings(enabled: true, cutoffHz: 60)
        let second = AudioLowPassSettings(enabled: false, cutoffHz: 400)
        try engine.setFirstLowPass(first); try engine.setSecondLowPass(second)
        try engine.setFirstDelay(milliseconds: 25)
        try engine.setFirstEqualizer(AudioEqualizerSettings(enabled: true, midDB: 3))
        let eq = engine.requestedEqualizers, delays = engine.requestedDelays
        precondition(trace.starts.isEmpty && engine.appliedLowPassFilters == nil)
        let gate = DispatchSemaphore(value: 0)
        trace.prepareNext(startGate: gate)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { trace.starts.count == 1 }
        var latest = first; latest.cutoffHz = 150
        try engine.setFirstLowPass(latest)
        gate.signal()
        try await waitUntil { engine.state == .running && engine.appliedLowPassFilters?.requested.first == latest }
        precondition(trace.starts.count == 2 && engine.appliedLowPassFilters == AppliedAudioLowPassFilters(
            requested: engine.requestedLowPassFilters, firstOutput: 101, secondOutput: 202))
        let count = trace.starts.count
        try engine.setFirstLowPass(latest)
        precondition(trace.starts.count == count && engine.state == .running)
        try engine.setSecondLowPass(AudioLowPassSettings(enabled: true, cutoffHz: 400))
        precondition(engine.state == .stopping && engine.appliedLowPassFilters == nil)
        latest.enabled = false
        try engine.setFirstLowPass(latest)
        try await waitUntil { engine.state == .running }
        precondition(trace.starts.count == count + 1 && engine.appliedLowPassFilters?.requested == engine.requestedLowPassFilters)
        precondition(engine.requestedEqualizers == eq && engine.requestedDelays == delays)
        try engine.resetFirstEqualizer()
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedLowPassFilters?.requested == engine.requestedLowPassFilters)
        trace.prepareNext(failsLowPass: true)
        latest.enabled = true
        try engine.setFirstLowPass(latest)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedLowPassFilters == nil && engine.requestedLowPassFilters.first == latest && trace.activeCount == 0)
        engine.stop(); try await waitUntil { engine.state == .ready }
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedLowPassFilters?.firstOutput == 505 && engine.appliedLowPassFilters?.requested.first == latest)
        let beforeStop = trace.starts.count
        latest.cutoffHz = 400
        try engine.setFirstLowPass(latest); engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(trace.starts.count == beforeStop && engine.requestedLowPassFilters.first == latest && engine.appliedLowPassFilters == nil)
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        engine.selectedOutputBecameUnavailable()
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedLowPassFilters == nil && engine.requestedLowPassFilters.first == latest && !trace.overlap)
        engine.stop(); try await waitUntil { engine.state == .ready }
        print("Engine low-pass: PASS (validation, identity, coalescing, cancellation, rollback, device loss, EQ/delay retention)")
    }

    @MainActor
    private static func checkLowPassInteractions() async throws {
        precondition(AudioLowPassPresentation.range == 60...400 && AudioLowPassPresentation.step == 5)
        for cutoff in stride(from: 60, through: 400, by: 5) {
            let value = Double(cutoff)
            precondition(AudioLowPassPresentation.quantized(value) == value)
            precondition(AudioLowPassPresentation.frequency(value) == "\(cutoff) Hz")
            try AudioLowPassSettings(cutoffHz: value).validate()
        }
        precondition(AudioLowPassPresentation.quantized(62.4) == 60 && AudioLowPassPresentation.quantized(62.5) == 65)
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { engine.shutdown() }
        let first = AudioLowPassAdjustment(), second = AudioLowPassAdjustment()
        let commitFirst: @MainActor (AudioLowPassSettings) -> Void = { try! engine.setFirstLowPass($0) }
        let commitSecond: @MainActor (AudioLowPassSettings) -> Void = { try! engine.setSecondLowPass($0) }
        precondition(engine.requestedLowPassFilters == AudioOutputLowPassFilters())
        precondition(AudioLowPassPresentation.appliedDescription(nil) == "Uygulanan Low-Pass: —")
        second.editingChanged(true, commit: commitSecond)
        for position in stride(from: 150.0, through: 250, by: 0.5) {
            second.updateCutoff(AudioLowPassPresentation.quantized(position), requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(second.preview?.cutoffHz == 250 && engine.requestedLowPassFilters.second.cutoffHz == 150 && trace.starts.isEmpty)
        second.editingChanged(false, commit: commitSecond)
        precondition(second.preview == nil && engine.requestedLowPassFilters.second == AudioLowPassSettings(cutoffHz: 250))
        second.setEnabled(true, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        precondition(engine.requestedLowPassFilters.second == AudioLowPassSettings(enabled: true, cutoffHz: 250))
        first.setEnabled(true, requested: engine.requestedLowPassFilters.first, commit: commitFirst)
        second.setEnabled(false, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        precondition(engine.requestedLowPassFilters.first == AudioLowPassSettings(enabled: true) && engine.requestedLowPassFilters.second.cutoffHz == 250)
        try engine.setFirstDelay(milliseconds: 25)
        try engine.setFirstEqualizer(AudioEqualizerSettings(enabled: true, bassDB: 3))
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let snapshot = engine.appliedLowPassFilters!
        precondition(AudioLowPassPresentation.applied(snapshot, first: true, selectedOutput: 101) == engine.requestedLowPassFilters.first)
        precondition(AudioLowPassPresentation.applied(snapshot, first: false, selectedOutput: 101) == nil)
        precondition(AudioLowPassPresentation.appliedDescription(snapshot.requested.second) == "Uygulanan Low-Pass: Kapalı (bypass)")
        let count = trace.starts.count
        second.editingChanged(true, commit: commitSecond)
        for position in stride(from: 250.0, through: 400, by: 1) {
            second.updateCutoff(AudioLowPassPresentation.quantized(position), requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(trace.starts.count == count && engine.appliedLowPassFilters == snapshot && second.preview?.cutoffHz == 400)
        second.editingChanged(false, commit: commitSecond)
        precondition(engine.state == .stopping && engine.appliedLowPassFilters == nil)
        try await waitUntil { engine.state == .running }
        precondition(trace.starts.count == count + 1 && engine.appliedLowPassFilters?.requested.second.cutoffHz == 400)
        precondition(engine.requestedDelays.firstMilliseconds == 25 && engine.requestedEqualizers.first.bassDB == 3)
        let retained = engine.requestedLowPassFilters
        try engine.resetFirstEqualizer()
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedLowPassFilters?.requested == retained)
        let noOp = trace.starts.count
        second.updateCutoff(400, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        try await Task.sleep(for: .milliseconds(350))
        precondition(second.preview == nil && trace.starts.count == noOp)
        // Keyboard/AX burst coalesces and toggle flushes its latest cutoff.
        second.updateCutoff(245, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        second.updateCutoff(255, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        second.setEnabled(true, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        try await waitUntil { engine.state == .running }
        precondition(engine.requestedLowPassFilters.second == AudioLowPassSettings(enabled: true, cutoffHz: 255))
        let keyboardStarts = trace.starts.count
        second.updateCutoff(260, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        second.updateCutoff(265, requested: engine.requestedLowPassFilters.second, commit: commitSecond)
        try await waitUntil { engine.state == .running && engine.appliedLowPassFilters?.requested.second.cutoffHz == 265 }
        precondition(trace.starts.count == keyboardStarts + 1 && second.preview == nil)
        // A separate delay text draft is unaffected by low-pass previews and cancellation.
        let delay = AudioDelayAdjustment()
        delay.beginTextEditing(requested: engine.requestedDelays.firstMilliseconds)
        delay.editText("40")
        first.updateCutoff(200, requested: engine.requestedLowPassFilters.first, commit: commitFirst)
        first.cancel()
        precondition(delay.draft == "40" && engine.requestedDelays.firstMilliseconds == 25)
        delay.cancel()
        trace.prepareNext(failsLowPass: true)
        first.setEnabled(false, requested: engine.requestedLowPassFilters.first, commit: commitFirst)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedLowPassFilters == nil && !engine.requestedLowPassFilters.first.enabled)
        first.cancel(); second.cancel()
        engine.stop(); try await waitUntil { engine.state == .ready }
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(AudioLowPassPresentation.applied(engine.appliedLowPassFilters, first: true, selectedOutput: 505) == engine.requestedLowPassFilters.first)
        precondition(!trace.overlap)
        engine.stop(); try await waitUntil { engine.state == .ready }
        print("Low-pass UI interactions: PASS (range/steps, preview, independent slots, bypass retention, device identity, restart/failure, EQ/delay)")
    }

    @MainActor
    private static func checkEngineEqualizers() async throws {
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { engine.shutdown() }
        let first = AudioEqualizerSettings(enabled: true, bassDB: 6, midDB: -2, trebleDB: 3)
        let second = AudioEqualizerSettings(enabled: true, bassDB: -4, midDB: -12, trebleDB: -12)
        try engine.setDelays(AudioDelaySettings(firstMilliseconds: 160, secondMilliseconds: 5))
        var delays = engine.requestedDelays
        try engine.setFirstEqualizer(first)
        try engine.setSecondEqualizer(second)
        let initial = engine.requestedEqualizers
        precondition(trace.starts.isEmpty && engine.appliedEqualizers == nil)
        for (key, minimum) in [(\AudioEqualizerSettings.bassDB, -6.0), (\.midDB, -12.0), (\.trebleDB, -12.0)] {
            for invalid in [minimum - 0.01, 6.01, Double.nan, .infinity, -.infinity] {
                for enabled in [false, true] {
                    var settings = second; settings[keyPath: key] = invalid; settings.enabled = enabled
                    do {
                        try engine.setEqualizers(AudioOutputEqualizers(first: .flat, second: settings))
                        preconditionFailure("Invalid EQ pair accepted")
                    } catch { precondition(engine.requestedEqualizers == initial) }
                }
            }
        }
        let gate = DispatchSemaphore(value: 0)
        trace.prepareNext(startGate: gate)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { trace.starts.count == 1 }
        precondition(engine.appliedEqualizers == nil)
        try engine.resetFirstEqualizer() // Pending while Start is in flight.
        gate.signal()
        try await waitUntil { engine.state == .running && engine.appliedEqualizers?.requested.first == .flat }
        precondition(trace.starts.count == 2 && engine.appliedEqualizers?.requested.second == second)
        precondition(engine.appliedEqualizers?.firstOutput == 101 && engine.appliedEqualizers?.secondOutput == 202)
        do {
            try engine.setEqualizers(AudioOutputEqualizers(first: first, second: AudioEqualizerSettings(bassDB: .nan)))
            preconditionFailure("Invalid running EQ accepted")
        } catch {
            precondition(engine.state == .running && engine.appliedEqualizers?.requested == engine.requestedEqualizers)
        }
        let count = trace.starts.count
        try engine.resetFirstEqualizer()
        precondition(engine.state == .running && trace.starts.count == count)
        try engine.setFirstEqualizer(first)
        precondition(engine.state == .stopping && engine.appliedEqualizers == nil && engine.appliedDelays == nil)
        var disabled = second; disabled.enabled = false
        try engine.setSecondEqualizer(disabled)
        try await waitUntil { engine.state == .running }
        precondition(trace.starts.count == count + 1 && engine.appliedEqualizers?.requested.second == disabled)
        precondition(engine.appliedDelays?.requested == delays && engine.requestedDelays == delays)
        for _ in 0..<3 {
            try engine.resetSecondEqualizer()
            try await waitUntil { engine.state == .running }
            try engine.setSecondEqualizer(second)
            try await waitUntil { engine.state == .running }
            try engine.setSecondEqualizer(disabled)
            try await waitUntil { engine.state == .running }
        }
        // Delay-triggered restarts must also carry both EQ requests unchanged.
        let retainedEqualizers = engine.requestedEqualizers
        try engine.setFirstDelay(milliseconds: 161)
        delays = engine.requestedDelays
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedEqualizers?.requested == retainedEqualizers && engine.appliedDelays?.requested == delays)
        await trace.firstSession?.deliverDeviceLoss()
        await Task.yield()
        precondition(engine.state == .running && engine.appliedEqualizers?.requested == engine.requestedEqualizers)
        engine.stop()
        try engine.resetFirstEqualizer() // Ordinary Stop retains the request without restarting.
        try await waitUntil { engine.state == .ready }
        precondition(engine.appliedEqualizers == nil && trace.activeCount == 0)
        engine.start(firstOutput: 202, secondOutput: 101) // Explicit stopped reselection uses slot values.
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedEqualizers == AppliedAudioEqualizers(requested: engine.requestedEqualizers,
            firstOutput: 202, secondOutput: 101))
        precondition(engine.appliedEqualizers?.requested.first == .flat && engine.appliedEqualizers?.requested.second == disabled)
        // A failed replacement retains both requests, releases resources, clears applied.
        trace.prepareNext(failsStart: true)
        try engine.setFirstEqualizer(first)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedEqualizers == nil && engine.appliedDelays == nil && trace.activeCount == 0)
        precondition(engine.requestedEqualizers.first == first && engine.requestedDelays == delays)
        engine.stop(); try await waitUntil { engine.state == .ready }
        // Cleanup failure blocks replacement until explicit Stop successfully retries.
        trace.prepareNext(cleanupFailures: 1)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let beforeFailure = trace.starts.count
        try engine.resetFirstEqualizer()
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(trace.starts.count == beforeFailure && engine.appliedEqualizers == nil)
        engine.stop(); try await waitUntil { engine.state == .ready }
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let beforeCancel = trace.starts.count
        try engine.setFirstEqualizer(first)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(trace.starts.count == beforeCancel && engine.requestedEqualizers.first == first)
        engine.start(firstOutput: 505, secondOutput: 202) // Fresh identity on reconnect.
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedEqualizers?.firstOutput == 505)
        try engine.resetFirstEqualizer()
        engine.selectedOutputBecameUnavailable()
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedEqualizers == nil && trace.activeCount == 0)
        engine.stop(); try await waitUntil { engine.state == .ready }
        let cancelledGate = DispatchSemaphore(value: 0)
        trace.prepareNext(startGate: cancelledGate)
        let beforeStart = trace.starts.count
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { trace.starts.count > beforeStart }
        engine.stop()
        try engine.resetSecondEqualizer()
        cancelledGate.signal()
        try await waitUntil { engine.state == .ready }
        precondition(engine.appliedEqualizers == nil && engine.requestedEqualizers.second == .flat)
        trace.prepareNext(reportsFailureDuringStart: true)
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedEqualizers == nil && trace.activeCount == 0 && !trace.overlap)
        engine.shutdown()
        precondition(engine.appliedEqualizers == nil && engine.requestedDelays == delays)
        print("Engine EQ: PASS (slot/device mapping, validation, requested/applied, pending/coalesced changes, bypass/Flat, delay retention, no overlap, failure/cancellation/stale session cleanup)")
    }

    @MainActor
    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure.expectedSuccessfulStart
    }

    @MainActor
    private static func checkContinuousSliderInteractions() async throws {
        let first = AudioDelayAdjustment(), second = AudioDelayAdjustment()
        let equalizer = AudioEqualizerAdjustment()
        var requested = 100.0, commits: [Double] = []
        let save: @MainActor (Double) -> Void = { requested = $0; commits.append($0) }
        defer { first.cancel(); second.cancel(); equalizer.cancel() }
        precondition(AudioSliderPosition.quantized(0.49, in: 0...1000) == 0)
        precondition(AudioSliderPosition.quantized(999.6, in: 0...1000) == 1000)
        precondition(AudioSliderPosition.quantized(-10, in: 0...1000) == 0)
        precondition(AudioSliderPosition.quantized(1001, in: 0...1000) == 1000)
        precondition(AudioSliderPosition.quantized(-5.6, in: AudioEqualizerSettings.bassRange) == -6)
        precondition(AudioSliderPosition.quantized(-11.6, in: AudioEqualizerSettings.midRange) == -12)
        precondition(AudioSliderPosition.quantized(5.7, in: AudioEqualizerSettings.trebleRange) == 6)
        first.editingChanged(true, commit: save)
        for raw in [100.1, 100.2, 100.49, 100.51, 100.8, 101.49] {
            first.update(AudioSliderPosition.quantized(raw, in: 0...1000), commit: save)
            precondition(first.displayed(requested).rounded() == first.displayed(requested))
            precondition(commits.isEmpty && requested == 100 && second.preview == nil)
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(commits.isEmpty && first.preview == 101)
        first.editingChanged(false, commit: save)
        precondition(commits == [101] && requested == 101 && first.preview == nil)
        first.beginTextEditing(requested: requested)
        first.step(1, requested: requested, commit: save)
        try await waitUntil { first.preview == nil }
        precondition(requested == 102 && first.draft == "102")
        first.editText("103")
        precondition(first.draft == "103")
        precondition(first.finishTextEditing(commit: save, discardInvalid: false))
        precondition(requested == 103 && first.draft == nil)
        var eqRequested = AudioEqualizerSettings(), eqCommits: [AudioEqualizerSettings] = []
        let saveEQ: @MainActor (AudioEqualizerSettings) -> Void = { eqRequested = $0; eqCommits.append($0) }
        equalizer.editingChanged(true, commit: saveEQ)
        for raw in [-5.9, -5.6, -5.4, -4.8] {
            equalizer.updateBand(\.bassDB, value: AudioSliderPosition.quantized(raw, in: AudioEqualizerSettings.bassRange),
                                 requested: eqRequested, commit: saveEQ)
        }
        precondition(eqCommits.isEmpty && equalizer.preview?.bassDB == -5 && eqRequested.bassDB == 0)
        equalizer.editingChanged(false, commit: saveEQ)
        precondition(eqCommits.count == 1 && eqRequested.bassDB == -5)
        print("Continuous sliders: PASS (quantization, bounds, integer previews, drag-only updates and one release commit)")
    }

    @MainActor
    private static func checkDetachedFocusMonitorLifecycle() {
        weak var released: DelayFocusDismissal.MonitorView?
        do {
            let view = DelayFocusDismissal.MonitorView()
            released = view
            var callbacks = 0
            for _ in 0..<5 {
                view.configure(active: true) { callbacks += 1 }
                precondition(view.window == nil && view.hitTest(.zero) == nil)
                view.configure(active: false) { callbacks += 1 }
                view.stopMonitoring()
            }
            DelayFocusDismissal.dismantleNSView(view, coordinator: ())
            precondition(callbacks == 0)
        }
        precondition(released == nil)
        print("Detached focus monitor: PASS (repeated setup/teardown, no hit target or retain cycle; no window/events)")
    }

    @MainActor
    private static func checkFocusCommitCoordination() async throws {
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        let first = AudioDelayAdjustment(), second = AudioDelayAdjustment()
        var firstCommits = 0, secondCommits = 0
        let commitFirst: @MainActor (Double) -> Void = { firstCommits += 1; try! engine.setFirstDelay(milliseconds: $0) }
        let commitSecond: @MainActor (Double) -> Void = { secondCommits += 1; try! engine.setSecondDelay(milliseconds: $0) }
        defer { first.cancel(); second.cancel(); engine.shutdown() }

        first.beginTextEditing(requested: 0)
        first.editText("226")
        precondition(first.finishTextEditing(commit: commitFirst, discardInvalid: false)) // Return
        precondition(first.finishTextEditing(commit: commitFirst, discardInvalid: true)) // subsequent blur
        precondition(firstCommits == 1 && engine.requestedDelays.firstMilliseconds == 226 && engine.appliedDelays == nil)

        first.beginTextEditing(requested: 226)
        first.editText("227")
        precondition(first.finishTextEditing(commit: commitFirst, discardInvalid: true)) // other field or blank
        second.beginTextEditing(requested: engine.requestedDelays.secondMilliseconds)
        second.editText("12")
        precondition(second.finishTextEditing(commit: commitSecond, discardInvalid: true))
        precondition(engine.requestedDelays == AudioDelaySettings(firstMilliseconds: 227, secondMilliseconds: 12))
        first.beginTextEditing(requested: 227)
        first.editText("-2")
        precondition(!first.finishTextEditing(commit: commitFirst, discardInvalid: true))
        precondition(first.hasInvalidInput && engine.requestedDelays.firstMilliseconds == 227 && firstCommits == 2)
        first.beginTextEditing(requested: 227)
        first.editText("300")
        first.cancelTextEditing(commit: commitFirst)
        precondition(first.finishTextEditing(commit: commitFirst, discardInvalid: true))
        precondition(engine.requestedDelays.firstMilliseconds == 227 && firstCommits == 2)

        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        first.beginTextEditing(requested: engine.requestedDelays.firstMilliseconds)
        first.editText("226")
        precondition(first.finishTextEditing(commit: commitFirst, discardInvalid: true))
        // The click's step action reads the engine after focus loss, not a stale view snapshot.
        first.step(1, requested: engine.requestedDelays.firstMilliseconds, commit: commitFirst)
        precondition(first.preview == 227 && engine.requestedDelays.firstMilliseconds == 226)
        try await waitUntil { first.preview == nil && engine.state == .running && engine.appliedDelays?.requested.firstMilliseconds == 227 }
        precondition(engine.requestedDelays.secondMilliseconds == 12 && secondCommits == 1 && !trace.overlap)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        print("Focus commit coordination: PASS (Return/blur idempotence, slots, validation, cancel, live requested value and serial restart; no GUI)")
    }

    @MainActor
    private static func checkPreciseDelayInput() async throws {
        for (text, expected) in [("0", 0.0), ("1000", 1000.0), ("226", 226.0), ("001", 1.0)] {
            precondition(AudioDelayAdjustment.parse(text) == expected)
        }
        for text in ["", "-1", "+1", "1.5", "1001", " 1", "abc", "١", "999999999999999999999999"] {
            precondition(AudioDelayAdjustment.parse(text) == nil)
        }
        let first = AudioDelayAdjustment(), second = AudioDelayAdjustment()
        var requested = 225.0, other = 10.0, commits: [Double] = []
        let save: @MainActor (Double) -> Void = { requested = $0; commits.append($0) }
        let saveOther: @MainActor (Double) -> Void = { other = $0 }
        defer { first.cancel(); second.cancel() }
        var notifications = 0
        let subscription = first.objectWillChange.sink { notifications += 1 }
        first.beginTextEditing(requested: requested)
        first.editText("226")
        precondition(first.draft == "226" && first.displayed(requested) == 225 && commits.isEmpty)
        precondition(first.finishTextEditing(commit: save, discardInvalid: false))
        precondition(requested == 226 && first.displayed(requested) == 226 && commits == [226])
        precondition(first.draft == nil && first.preview == nil && notifications > 0)
        first.editText("226") // A late TextField setter after Return cannot resurrect the session.
        precondition(first.draft == nil)
        precondition(first.finishTextEditing(commit: save, discardInvalid: true)) // focus loss after Return
        precondition(commits == [226])
        withExtendedLifetime(subscription) {}
        first.beginTextEditing(requested: requested)
        first.editText("1.5")
        precondition(!first.finishTextEditing(commit: save, discardInvalid: false))
        precondition(first.hasInvalidInput && first.draft == "1.5" && requested == 226)
        precondition(!first.finishTextEditing(commit: save, discardInvalid: true))
        precondition(first.draft == nil && first.hasInvalidInput && requested == 226)
        first.step(1, requested: requested, commit: save)
        first.step(1, requested: requested, commit: save)
        first.step(-1, requested: requested, commit: save)
        precondition(first.displayed(requested) == 227 && requested == 226 && other == 10)
        second.step(-1, requested: other, commit: saveOther)
        try await waitUntil { first.preview == nil && second.preview == nil }
        precondition(requested == 227 && other == 9 && commits == [226, 227])
        first.step(-1, requested: 0, commit: save)
        first.step(1, requested: 1000, commit: save)
        precondition(first.preview == nil && commits == [226, 227])
        first.beginTextEditing(requested: requested)
        first.editText("1000")
        first.step(-1, requested: requested, commit: save)
        precondition(first.draft == "999" && first.displayed(requested) == 999)
        first.editText("23") // typing cancels the step timer and preserves a partial draft
        try await Task.sleep(for: .milliseconds(350))
        precondition(first.draft == "23" && requested == 227)
        first.commit(save) // Start/Stop flushes a valid draft once.
        precondition(requested == 23 && first.preview == nil && first.draft == nil)
        try await Task.sleep(for: .milliseconds(350))
        precondition(commits == [226, 227, 23])
        first.step(1, requested: requested, commit: save)
        first.beginTextEditing(requested: requested)
        first.editText("invalid")
        precondition(!first.finishTextEditing(commit: save, discardInvalid: true))
        precondition(requested == 24 && first.hasInvalidInput && first.draft == nil && first.preview == nil)
        first.beginTextEditing(requested: requested)
        first.editText("invalid")
        first.commit(save)
        precondition(requested == 24 && first.hasInvalidInput && first.draft == nil)
        first.beginTextEditing(requested: requested)
        first.editText("30")
        first.cancelTextEditing(commit: save)
        precondition(first.draft == nil && requested == 24)
        first.editText("30")
        precondition(first.draft == nil)
        first.beginTextEditing(requested: requested)
        first.editText("500")
        first.useSlider()
        first.editingChanged(true, commit: save)
        first.update(400, commit: save)
        precondition(first.displayed(requested) == 400 && requested == 24 && first.draft == nil)
        first.editingChanged(false, commit: save)
        precondition(requested == 400 && commits.last == 400)
        print("Precise delay input: PASS (parsing, validation, steps, preview isolation, coalescing, draft flush/cancel and slider handoff)")
    }

    @MainActor
    private static func checkDelayInteractions() async throws {
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        let first = AudioDelayAdjustment(), second = AudioDelayAdjustment()
        defer { first.cancel(); second.cancel(); engine.shutdown() }
        let commitFirst: @MainActor (Double) -> Void = { try! engine.setFirstDelay(milliseconds: $0) }
        let commitSecond: @MainActor (Double) -> Void = { try! engine.setSecondDelay(milliseconds: $0) }

        // A long drag stays a preview, even past the keyboard debounce interval.
        first.editingChanged(true, commit: commitFirst)
        for value in 0...160 { first.update(Double(value), commit: commitFirst) }
        try await Task.sleep(for: .milliseconds(350))
        precondition(first.preview == 160 && engine.requestedDelays == AudioDelaySettings())
        precondition(engine.appliedDelays == nil && trace.starts.isEmpty)
        first.editingChanged(false, commit: commitFirst)
        precondition(first.preview == nil && engine.requestedDelays.firstMilliseconds == 160)

        // Keyboard/AX input without editing callbacks commits only its latest value.
        for value in 0...1000 { second.update(Double(value), commit: commitSecond) }
        try await waitUntil { second.preview == nil }
        precondition(engine.requestedDelays == AudioDelaySettings(firstMilliseconds: 160, secondMilliseconds: 1000))
        precondition(engine.appliedDelays == nil && trace.starts.isEmpty)

        // Changing/removing a selected device cancels a preview and any stale task.
        second.update(999, commit: commitSecond)
        second.cancel()
        try await Task.sleep(for: .milliseconds(350))
        precondition(second.preview == nil && engine.requestedDelays.secondMilliseconds == 1000)
        engine.start(firstOutput: 101, secondOutput: 202)
        precondition(!engine.canStart && engine.canStop && !engine.canChangeSelection)
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedDelays?.firstFrames == 7056 && engine.appliedDelays?.secondFrames == 44100)
        precondition(engine.appliedDelays?.firstOutput == 101 && engine.appliedDelays?.secondOutput == 202)

        first.editingChanged(true, commit: commitFirst)
        for value in 0...250 { first.update(Double(value), commit: commitFirst) }
        try await Task.sleep(for: .milliseconds(350))
        precondition(trace.starts.count == 1 && engine.appliedDelays?.requested.firstMilliseconds == 160)
        first.editingChanged(false, commit: commitFirst)
        precondition(engine.state == .stopping && engine.appliedDelays == nil && !engine.canChangeSelection)
        second.editingChanged(true, commit: commitSecond)
        second.update(5, commit: commitSecond)
        second.editingChanged(false, commit: commitSecond)
        try await waitUntil { engine.state == .running }
        precondition(trace.starts.count == 2 && !trace.overlap)
        precondition(engine.appliedDelays?.requested == AudioDelaySettings(firstMilliseconds: 250, secondMilliseconds: 5))
        precondition(abs(engine.appliedDelays!.secondMilliseconds - 5.011337868) < 1e-8)

        // Rapid keyboard changes during playback also produce one controlled restart.
        for value in 0...100 { first.update(Double(value), commit: commitFirst) }
        try await waitUntil { engine.state == .running && engine.appliedDelays?.requested.firstMilliseconds == 100 }
        precondition(first.preview == nil && trace.starts.count == 3 && !trace.overlap)
        trace.prepareNext(failsStart: true)
        first.editingChanged(true, commit: commitFirst)
        first.update(333, commit: commitFirst)
        first.editingChanged(false, commit: commitFirst)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(first.preview == nil && engine.requestedDelays.firstMilliseconds == 333)
        precondition(engine.appliedDelays == nil && trace.activeCount == 0 && !engine.canChangeSelection)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(engine.canChangeSelection && engine.canStart && !engine.canStop)

        // Start flushes a pending keyboard selection; its old timer cannot restart later.
        first.update(0, commit: commitFirst)
        second.beginTextEditing(requested: engine.requestedDelays.secondMilliseconds)
        second.editText("160")
        first.commit(commitFirst); second.commit(commitSecond)
        let startsBefore = trace.starts.count
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        try await Task.sleep(for: .milliseconds(350))
        precondition(trace.starts.count == startsBefore + 1 && !trace.overlap)
        precondition(engine.appliedDelays?.requested == AudioDelaySettings(firstMilliseconds: 0, secondMilliseconds: 160))
        first.beginTextEditing(requested: engine.requestedDelays.firstMilliseconds)
        first.editText("42")
        engine.stop()
        first.commit(commitFirst)
        try await waitUntil { engine.state == .ready }
        precondition(engine.requestedDelays.firstMilliseconds == 42 && engine.appliedDelays == nil)
        precondition(trace.starts.count == startsBefore + 1 && !trace.overlap)
        print("Delay UI interactions: PASS (drag preview/release, independent keyboard coalescing, cancellation, confirmed rounding, restart failure/recovery, lifecycle controls; no GUI/capture)")
    }

    @MainActor
    private static func checkEqualizerInteractions() async throws {
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        let first = AudioEqualizerAdjustment(), second = AudioEqualizerAdjustment()
        defer { first.cancel(); second.cancel(); engine.shutdown() }
        let commitFirst: @MainActor (AudioEqualizerSettings) -> Void = { try! engine.setFirstEqualizer($0) }
        let commitSecond: @MainActor (AudioEqualizerSettings) -> Void = { try! engine.setSecondEqualizer($0) }
        let resetFirst: @MainActor () -> Void = { try! engine.resetFirstEqualizer() }
        let resetSecond: @MainActor () -> Void = { try! engine.resetSecondEqualizer() }
        for value in -12...6 {
            let expected = value > 0 ? "+\(value) dB" : value < 0 ? "−\(-value) dB" : "0 dB"
            precondition(AudioEqualizerPresentation.decibels(Double(value)) == expected)
        }
        try engine.setDelays(AudioDelaySettings(firstMilliseconds: 224, secondMilliseconds: 5))
        let delays = engine.requestedDelays
        first.editingChanged(true, commit: commitFirst)
        for value in -6...6 {
            first.updateBand(\.bassDB, value: Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(first.preview?.bassDB == 6 && engine.requestedEqualizers == AudioOutputEqualizers())
        precondition(trace.starts.isEmpty && engine.appliedEqualizers == nil)
        first.editingChanged(false, commit: commitFirst)
        precondition(engine.requestedEqualizers.first.bassDB == 6 && !engine.requestedEqualizers.first.enabled)
        // Changes to several bands share one pending snapshot; the latest values survive.
        for value in -6...3 {
            first.updateBand(\.midDB, value: Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
            first.updateBand(\.trebleDB, value: -Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
        }
        try await waitUntil { first.preview == nil }
        let gains = engine.requestedEqualizers.first
        precondition(gains == AudioEqualizerSettings(enabled: false, bassDB: 6, midDB: 3, trebleDB: -3))
        first.setEnabled(true, requested: gains, commit: commitFirst)
        first.setEnabled(false, requested: engine.requestedEqualizers.first, commit: commitFirst)
        first.setEnabled(true, requested: engine.requestedEqualizers.first, commit: commitFirst)
        precondition(engine.requestedEqualizers.first.bassDB == 6 && engine.requestedEqualizers.first.midDB == 3)
        precondition(engine.requestedEqualizers.second == AudioEqualizerSettings())
        // Toggle resolves a pending band edit; Flat cancels pending edits before engine reset.
        second.updateBand(\.bassDB, value: -4, requested: engine.requestedEqualizers.second, commit: commitSecond)
        second.updateBand(\.midDB, value: -12, requested: engine.requestedEqualizers.second, commit: commitSecond)
        second.updateBand(\.trebleDB, value: -12, requested: engine.requestedEqualizers.second, commit: commitSecond)
        second.setEnabled(true, requested: engine.requestedEqualizers.second, commit: commitSecond)
        precondition(engine.requestedEqualizers.second == AudioEqualizerSettings(enabled: true, bassDB: -4, midDB: -12, trebleDB: -12))
        second.updateBand(\.trebleDB, value: 6, requested: engine.requestedEqualizers.second, commit: commitSecond)
        second.resetEqualizer(resetSecond)
        try await Task.sleep(for: .milliseconds(350))
        precondition(second.preview == nil && engine.requestedEqualizers.second == .flat)
        // Start flushes the preview; its cancelled timer must not restart this session.
        first.updateBand(\.trebleDB, value: -2, requested: engine.requestedEqualizers.first, commit: commitFirst)
        first.commit(commitFirst); first.cancel()
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        try await Task.sleep(for: .milliseconds(350))
        precondition(trace.starts.count == 1)
        let applied = engine.appliedEqualizers!
        precondition(AudioEqualizerPresentation.applied(applied, first: true, selectedOutput: 101) == engine.requestedEqualizers.first)
        precondition(AudioEqualizerPresentation.applied(applied, first: false, selectedOutput: 202) == .flat)
        precondition(AudioEqualizerPresentation.applied(applied, first: true, selectedOutput: 202) == nil)
        precondition(AudioEqualizerPresentation.applied(applied, first: false, selectedOutput: nil) == nil)
        precondition(AudioEqualizerPresentation.appliedDescription(nil) == "Uygulanan EQ: —")
        precondition(AudioEqualizerPresentation.appliedDescription(gains) == "Uygulanan EQ: Kapalı (bypass)")
        precondition(AudioEqualizerPresentation.appliedDescription(.flat).contains("Bass 0 dB · Mid 0 dB · Treble 0 dB"))
        // Running drag commits only on release; the other output joins the serial restart.
        first.editingChanged(true, commit: commitFirst)
        for value in -6...2 {
            first.updateBand(\.bassDB, value: Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
        }
        try await Task.sleep(for: .milliseconds(350))
        precondition(trace.starts.count == 1 && engine.appliedEqualizers == applied)
        first.editingChanged(false, commit: commitFirst)
        precondition(engine.state == .stopping && engine.appliedEqualizers == nil)
        second.setEnabled(false, requested: engine.requestedEqualizers.second, commit: commitSecond)
        try await waitUntil { engine.state == .running }
        precondition(trace.starts.count == 2 && engine.appliedEqualizers?.requested.first.bassDB == 2)
        precondition(engine.appliedEqualizers?.requested.second.enabled == false && engine.appliedDelays?.requested == delays)
        // Keyboard/AX burst across bands yields one restart with the latest whole output.
        for value in -6...6 {
            first.updateBand(\.bassDB, value: Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
            first.updateBand(\.midDB, value: -Double(value), requested: engine.requestedEqualizers.first, commit: commitFirst)
        }
        first.updateBand(\.midDB, value: -12, requested: engine.requestedEqualizers.first, commit: commitFirst)
        first.updateBand(\.trebleDB, value: -12, requested: engine.requestedEqualizers.first, commit: commitFirst)
        try await waitUntil { engine.state == .running && engine.appliedEqualizers?.requested.first.midDB == -12 }
        precondition(engine.appliedEqualizers?.requested.first.trebleDB == -12)
        precondition(trace.starts.count == 3 && engine.appliedEqualizers?.requested.first.bassDB == 6)
        first.resetEqualizer(resetFirst)
        try await waitUntil { engine.state == .running }
        let flatStarts = trace.starts.count
        first.resetEqualizer(resetFirst)
        precondition(trace.starts.count == flatStarts && engine.state == .running)
        // Explicit Stop cancels restart first, then stores pending edits for next Start.
        first.updateBand(\.bassDB, value: -3, requested: engine.requestedEqualizers.first, commit: commitFirst)
        engine.stop()
        first.commit(commitFirst); first.cancel()
        try await waitUntil { engine.state == .ready }
        try await Task.sleep(for: .milliseconds(350))
        precondition(trace.starts.count == flatStarts && engine.requestedEqualizers.first.bassDB == -3)
        precondition(engine.appliedEqualizers == nil && engine.requestedDelays == delays)
        // Reselection/disappearance cancels preview; requested slot values remain unchanged.
        first.updateBand(\.bassDB, value: 5, requested: engine.requestedEqualizers.first, commit: commitFirst)
        first.cancel()
        try await Task.sleep(for: .milliseconds(350))
        precondition(engine.requestedEqualizers.first.bassDB == -3)
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(AudioEqualizerPresentation.applied(engine.appliedEqualizers, first: true, selectedOutput: 101) == nil)
        precondition(AudioEqualizerPresentation.applied(engine.appliedEqualizers, first: true, selectedOutput: 505)?.bassDB == -3)
        trace.prepareNext(failsStart: true)
        first.updateBand(\.midDB, value: 4, requested: engine.requestedEqualizers.first, commit: commitFirst)
        first.commit(commitFirst)
        second.updateBand(\.midDB, value: 5, requested: engine.requestedEqualizers.second, commit: commitSecond)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        first.cancel(); second.cancel() // Same cancellation policy as ContentView's failure observer.
        try await Task.sleep(for: .milliseconds(350))
        precondition(engine.appliedEqualizers == nil && engine.requestedEqualizers.first.midDB == 4)
        precondition(engine.requestedEqualizers.second.midDB == 0 && trace.activeCount == 0)
        engine.stop(); try await waitUntil { engine.state == .ready }
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedEqualizers?.requested == engine.requestedEqualizers && engine.appliedDelays?.requested == delays)
        precondition(!trace.overlap)
        engine.stop(); try await waitUntil { engine.state == .ready }
        print("EQ UI interactions: PASS (signed dB, drag/debounce, band/output independence, toggle gain retention, Flat, requested/applied identity, Start/Stop flush, reselection/error cancellation, delay retention, serial restarts; no GUI/capture)")
    }

    @MainActor
    private static func checkEngineDelays() async throws {
        let trace = EngineSessionTrace()
        let worker = AudioEngineWorker { trace.make(queue: $0, handler: $1) }
        let engine = AudioEngine(volumeHardware: FakeVolumeHardware(), worker: worker)
        defer { engine.shutdown() }
        precondition(engine.requestedDelays == AudioDelaySettings() && engine.appliedDelays == nil)
        try engine.setFirstDelay(milliseconds: 5)
        try engine.setSecondDelay(milliseconds: 160)
        precondition(engine.state == .ready && engine.appliedDelays == nil)
        for invalid in [-1, 1000.01, Double.nan, .infinity] {
            do { try engine.setFirstDelay(milliseconds: invalid); preconditionFailure("Invalid delay accepted") }
            catch { precondition(engine.requestedDelays.firstMilliseconds == 5) }
        }
        let startGate = DispatchSemaphore(value: 0)
        trace.prepareNext(startGate: startGate)
        engine.start(firstOutput: 101, secondOutput: 202)
        precondition(engine.state == .starting && engine.appliedDelays == nil)
        try await waitUntil { trace.starts.count == 1 }
        // A request received while Start is in flight must eventually apply too.
        try engine.setFirstDelay(milliseconds: 10)
        startGate.signal()
        try await waitUntil { engine.state == .running && engine.appliedDelays?.requested.firstMilliseconds == 10 }
        precondition(engine.appliedDelays?.secondFrames == 7056 && engine.requestedDelays.secondMilliseconds == 160)
        precondition(engine.appliedDelays?.firstOutput == 101 && engine.appliedDelays?.secondOutput == 202)
        precondition(trace.starts.count == 2 && !trace.overlap)
        try engine.setFirstDelay(milliseconds: 10) // unchanged request is a no-op
        do {
            try engine.setDelays(AudioDelaySettings(firstMilliseconds: 500, secondMilliseconds: .nan))
            preconditionFailure("Invalid pair accepted")
        } catch {
            precondition(engine.state == .running && engine.requestedDelays.firstMilliseconds == 10)
            precondition(engine.appliedDelays?.firstFrames == 441 && trace.starts.count == 2)
        }
        // Repeated requests during restart collapse into the latest pair.
        try engine.setFirstDelay(milliseconds: 250)
        precondition(engine.state == .stopping && engine.appliedDelays == nil)
        try engine.setFirstDelay(milliseconds: 1000)
        try engine.setSecondDelay(milliseconds: 5)
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedDelays?.firstFrames == 44100 && engine.appliedDelays?.secondFrames == 221)
        precondition(trace.starts.count == 3 && !trace.overlap)
        // A late failure from an old session cannot tear down its replacement.
        await trace.firstSession?.deliverDeviceLoss()
        await Task.yield()
        precondition(engine.state == .running)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(engine.appliedDelays == nil && engine.requestedDelays.firstMilliseconds == 1000)
        try engine.setSecondDelay(milliseconds: 0)
        engine.start(firstOutput: 202, secondOutput: 101)
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedDelays?.firstOutput == 202 && engine.appliedDelays?.secondOutput == 101)
        precondition(engine.appliedDelays?.firstFrames == 44100 && engine.appliedDelays?.secondFrames == 0)
        // Runtime startup failure: keep the request, clear applied, and release both paths.
        trace.prepareNext(failsStart: true)
        try engine.setFirstDelay(milliseconds: 0)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedDelays == nil && engine.configuration.isEmpty && trace.activeCount == 0)
        precondition(engine.requestedDelays == AudioDelaySettings())
        engine.stop(); try await waitUntil { engine.state == .ready }
        // Stop during reconfiguration cancels restart; pending settings survive.
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let count = trace.starts.count
        try engine.setSecondDelay(milliseconds: 50)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(trace.starts.count == count && engine.requestedDelays.secondMilliseconds == 50)
        // Teardown failure prevents a new session; an explicit Stop retries ownership.
        trace.prepareNext(cleanupFailures: 1)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let beforeFailure = trace.starts.count
        try engine.setFirstDelay(milliseconds: 160)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(trace.starts.count == beforeFailure && engine.appliedDelays == nil)
        engine.stop(); try await waitUntil { engine.state == .ready }
        precondition(trace.activeCount == 0 && !trace.overlap)
        // Device loss during a restart cancels it and reports an error.
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let beforeLoss = trace.starts.count
        try engine.setFirstDelay(milliseconds: 5)
        engine.selectedOutputBecameUnavailable()
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(trace.starts.count == beforeLoss && engine.appliedDelays == nil && trace.activeCount == 0)
        engine.stop(); try await waitUntil { engine.state == .ready }
        // Closely sequenced duplicate notifications and an explicit Stop converge to
        // one cleanup; a subsequent Start uses the freshly discovered device identity.
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        let startsBeforeConcurrentLoss = trace.starts.count
        trace.latestSession?.simulateDeviceLoss()
        trace.latestSession?.simulateDeviceLoss()
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(trace.activeCount == 0 && trace.starts.count == startsBeforeConcurrentLoss)
        precondition(trace.latestSession?.stopCalls == 1)
        engine.start(firstOutput: 505, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(engine.appliedDelays?.firstOutput == 505 && engine.appliedDelays?.secondOutput == 202)
        engine.stop(); try await waitUntil { engine.state == .ready }
        // Stop while Start is blocked invalidates its eventual success publication.
        let cancelledGate = DispatchSemaphore(value: 0)
        trace.prepareNext(startGate: cancelledGate)
        let beforeCancel = trace.starts.count
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { trace.starts.count > beforeCancel }
        engine.stop()
        try engine.setSecondDelay(milliseconds: 160)
        cancelledGate.signal()
        try await waitUntil { engine.state == .ready }
        precondition(engine.appliedDelays == nil && trace.activeCount == 0)
        precondition(engine.requestedDelays.secondMilliseconds == 160 && trace.starts.count == beforeCancel + 1)
        trace.prepareNext(reportsFailureDuringStart: true)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(engine.appliedDelays == nil && trace.activeCount == 0)
        print("Engine delays: PASS (requested/applied, start/stop persistence, restart/coalescing/cancellation, failures, stale callbacks, source-frame PCM mapping)")
    }
}

private enum TestFailure: LocalizedError {
    case startup
    case cleanup
    case expectedStartupFailure
    case expectedSuccessfulStart
    case expectedDeviceLossFailure
    case simulatedDeviceLoss
    case sessionNotCreated

    var errorDescription: String? {
        switch self {
        case .startup: return "simulated partial startup"
        case .cleanup: return "simulated cleanup failure"
        case .expectedStartupFailure: return "Expected startup failure was not returned."
        case .expectedSuccessfulStart: return "Expected worker start to succeed."
        case .expectedDeviceLossFailure: return "Expected device-loss failure was not returned."
        case .simulatedDeviceLoss: return "simulated selected-device loss"
        case .sessionNotCreated: return "Test audio session was not created."
        }
    }
}

private final class FakeAudioSession: AudioSessionLifecycle, @unchecked Sendable {
    let configuration = "test dual session"
    private let queue: DispatchQueue
    private let failureHandler: AudioSessionFailureHandler
    private let failsDuringStart: Bool
    private let failsLowPass: Bool
    private var cleanupFailuresRemaining: Int
    private(set) var hasResources = false
    private(set) var receivedOutputs: [AudioDeviceID] = []
    private(set) var stopCalls = 0
    private(set) var appliedDelays: AppliedAudioDelays?
    private(set) var appliedEqualizers: AppliedAudioEqualizers?
    private(set) var appliedLowPassFilters: AppliedAudioLowPassFilters?
    private let startGate: DispatchSemaphore?
    private let onStart: @Sendable (AudioDelaySettings) -> Void
    private let onStop: @Sendable () -> Void
    private let reportsFailureDuringStart: Bool

    init(queue: DispatchQueue, failureHandler: AudioSessionFailureHandler,
         failsDuringStart: Bool = false, failsLowPass: Bool = false, cleanupFailuresRemaining: Int = 0,
         startGate: DispatchSemaphore? = nil,
         reportsFailureDuringStart: Bool = false,
         onStart: @escaping @Sendable (AudioDelaySettings) -> Void = { _ in },
         onStop: @escaping @Sendable () -> Void = {}) {
        self.queue = queue
        self.failureHandler = failureHandler
        self.failsDuringStart = failsDuringStart
        self.failsLowPass = failsLowPass
        self.cleanupFailuresRemaining = cleanupFailuresRemaining
        self.startGate = startGate; self.onStart = onStart; self.onStop = onStop
        self.reportsFailureDuringStart = reportsFailureDuringStart
    }

    func start(firstOutput: AudioDeviceID, secondOutput: AudioDeviceID, delays: AudioDelaySettings,
               equalizers: AudioOutputEqualizers, lowPassFilters: AudioOutputLowPassFilters) throws {
        receivedOutputs = [firstOutput, secondOutput]
        hasResources = true
        onStart(delays)
        if let startGate, startGate.wait(timeout: .now() + 5) != .success { throw TestFailure.startup }
        if failsDuringStart { throw TestFailure.startup }
        if reportsFailureDuringStart { failureHandler.report("simulated immediate IO failure") }
        appliedDelays = AppliedAudioDelays(requested: delays, firstOutput: firstOutput, secondOutput: secondOutput,
                                          sourceRate: 44100,
                                          firstFrames: UInt32(floor(delays.firstMilliseconds * 44.1 + 0.5)),
                                          secondFrames: UInt32(floor(delays.secondMilliseconds * 44.1 + 0.5)))
        appliedEqualizers = AppliedAudioEqualizers(requested: equalizers, firstOutput: firstOutput, secondOutput: secondOutput)
        if failsLowPass { throw AudioPathError.unsupported("simulated low-pass configuration failure") }
        appliedLowPassFilters = AppliedAudioLowPassFilters(requested: lowPassFilters, firstOutput: firstOutput, secondOutput: secondOutput)
    }

    func stop() -> [String] {
        stopCalls += 1
        appliedDelays = nil
        appliedEqualizers = nil
        appliedLowPassFilters = nil
        if cleanupFailuresRemaining > 0 {
            cleanupFailuresRemaining -= 1
            return [TestFailure.cleanup.localizedDescription]
        }
        hasResources = false
        onStop()
        return []
    }

    func simulateDeviceLoss() {
        queue.async { [failureHandler] in
            failureHandler.report("simulated selected-device loss")
        }
    }

    func deliverDeviceLoss() async {
        await withCheckedContinuation { continuation in
            queue.async { [queue, failureHandler] in
                failureHandler.report("simulated stale selected-device loss")
                queue.async { continuation.resume() }
            }
        }
    }
}

// Locks/gates are harness-only; no production audio callback enters this fixture.
private final class EngineSessionTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedStarts: [AudioDelaySettings] = []
    private var active: Set<Int> = []
    private var sessions: [FakeAudioSession] = []
    private var sawOverlap = false
    private var nextFails = false, nextLowPassFails = false, nextCleanup = 0
    private var nextGate: DispatchSemaphore?
    private var nextImmediateFailure = false
    var starts: [AudioDelaySettings] { lock.withLock { recordedStarts } }
    var overlap: Bool { lock.withLock { sawOverlap } }
    var activeCount: Int { lock.withLock { active.count } }
    var latestSession: FakeAudioSession? { lock.withLock { sessions.last } }
    var firstSession: FakeAudioSession? { lock.withLock { sessions.first } }
    func prepareNext(failsStart: Bool = false, failsLowPass: Bool = false, cleanupFailures: Int = 0, startGate: DispatchSemaphore? = nil,
                     reportsFailureDuringStart: Bool = false) {
        lock.withLock {
            nextFails = failsStart; nextLowPassFails = failsLowPass; nextCleanup = cleanupFailures; nextGate = startGate
            nextImmediateFailure = reportsFailureDuringStart
        }
    }
    func make(queue: DispatchQueue, handler: AudioSessionFailureHandler) -> FakeAudioSession {
        lock.withLock {
            let id = sessions.count
            let session = FakeAudioSession(queue: queue, failureHandler: handler,
                                           failsDuringStart: nextFails, failsLowPass: nextLowPassFails, cleanupFailuresRemaining: nextCleanup, startGate: nextGate,
                                           reportsFailureDuringStart: nextImmediateFailure,
                                           onStart: { [weak self] delays in
                                               guard let self else { return }
                                               self.lock.withLock {
                                                   self.sawOverlap = self.sawOverlap || !self.active.isEmpty
                                                   self.active.insert(id); self.recordedStarts.append(delays)
                                               }
                                           }, onStop: { [weak self] in
                                               guard let self else { return }
                                               _ = self.lock.withLock { self.active.remove(id) }
                                           })
            nextFails = false; nextLowPassFails = false; nextCleanup = 0; nextGate = nil; nextImmediateFailure = false
            sessions.append(session)
            return session
        }
    }
}

private final class TestSessionBox: @unchecked Sendable {
    var session: FakeAudioSession?
}

private final class TestResultBox<Value>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: Value?

    func store(_ value: Value) {
        self.value = value
        semaphore.signal()
    }

    func wait() throws -> Value {
        guard semaphore.wait(timeout: .now() + 5) == .success, let value else {
            throw TestFailure.expectedSuccessfulStart
        }
        return value
    }
}

@MainActor
private final class FakeVolumeHardware: VolumeHardware {
    var current: AudioDeviceID = 999
    var uids: [AudioDeviceID: String] = [:]
    var removed: Set<AudioDeviceID> = []
    var volumes: [AudioDeviceID: Float] = [101: 0.8, 202: 0.6]
    var mutes: [AudioDeviceID: Bool] = [101: false, 202: false]
    var writes: [(AudioDeviceID, Float)] = []
    var muteWrites: [(AudioDeviceID, Bool)] = []
    var callback: (@MainActor () -> Void)?
    var onMuteWrite: ((Bool) -> Void)?
    var failVolume = false
    var failMute = false
    var missingMute = false
    var failUID: Set<AudioDeviceID> = []
    func defaultOutput() throws -> AudioDeviceID { current }
    func uid(_ id: AudioDeviceID) throws -> String {
        if removed.contains(id) { throw AudioPathError.status("uid", kAudioHardwareBadDeviceError) }
        if failUID.contains(id) { throw AudioPathError.unsupported("transient uid error") }
        return uids[id] ?? "test-\(id)"
    }
    func isDeviceAvailable(_ id: AudioDeviceID) -> Bool { !removed.contains(id) }
    var quantizeVolumeReadback: ((Float) -> Float)?
    func volume(_ id: AudioDeviceID) throws -> Float {
        guard !removed.contains(id), let v = volumes[id] else { throw AudioPathError.unsupported("volume unavailable") }
        return v
    }
    func mute(_ id: AudioDeviceID) throws -> Bool {
        guard !removed.contains(id), !missingMute, let v = mutes[id] else { throw AudioPathError.unsupported("mute unavailable") }
        return v
    }
    func setVolume(_ value: Float, _ id: AudioDeviceID) throws {
        if failVolume { throw AudioPathError.unsupported("volume write failed") }
        writes.append((id, value)); volumes[id] = quantizeVolumeReadback?(value) ?? value
    }
    func setMute(_ value: Bool, _ id: AudioDeviceID) throws {
        if failMute { throw AudioPathError.unsupported("mute write failed") }
        onMuteWrite?(value)
        muteWrites.append((id, value)); mutes[id] = value
    }
    func observe(_ ids: [AudioDeviceID], change: @escaping @MainActor () -> Void) throws { callback = change }
    func removeObservers() { callback = nil }
    func notify() { callback?() }
}

extension AudioControlChecks {
    @MainActor
    private static func checkVolumeFollow() {
        let suite = "Sinkronayz.T07.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hw = FakeVolumeHardware()
        let follow = AudioVolumeFollow(hardware: hw, defaults: defaults)
        follow.start([101, 202])
        precondition(follow.status != nil && hw.writes.isEmpty && hw.muteWrites.isEmpty)
        hw.current = 101; hw.notify()
        precondition(abs(follow.maximum(for: "test-202")! - 0.75) < 0.0001)
        hw.volumes[101] = 0.4; hw.notify()
        precondition(abs(hw.volumes[202]! - 0.3) < 0.0001 && hw.writes.allSatisfy { $0.0 == 202 })
        let count = hw.writes.count
        hw.notify(); hw.notify()
        precondition(hw.writes.count == count)
        hw.volumes[202] = 0.9; hw.notify()
        precondition(hw.volumes[101] == 0.4 && hw.writes.count == count)
        hw.volumes[101] = 0.2; hw.notify()
        hw.volumes[101] = 0.6; hw.notify()
        follow.setMaximum(0.5, for: "test-202")
        precondition(abs(hw.volumes[202]! - 0.3) < 0.0001)
        precondition(defaults.float(forKey: "volumeFollow.maximum.test-202") == 0.5)
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[202] == true && hw.muteWrites.count == 1)
        hw.current = 999; hw.notify()
        let pausedWrites = hw.writes.count, pausedMutes = hw.muteWrites.count
        hw.volumes[101] = 0.7; hw.notify()
        precondition(hw.writes.count == pausedWrites && hw.muteWrites.count == pausedMutes && hw.mutes[202] == true)
        hw.current = 101; hw.notify()
        hw.volumes[101] = 0.8; hw.notify()
        precondition(abs(hw.volumes[202]! - 0.4) < 0.0001 && hw.mutes[202] == true)
        let ownedWrites = hw.muteWrites.count
        follow.start([101, 202]) // reconfiguration retains owned mute
        precondition(hw.mutes[202] == true && hw.muteWrites.count == ownedWrites)
        hw.mutes[202] = false; hw.notify()
        hw.notify(); hw.volumes[101] = 0.7; hw.notify()
        precondition(hw.mutes[202] == false && hw.muteWrites.count == ownedWrites)
        hw.mutes[101] = false; hw.notify()
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[202] == true)
        hw.current = 202; hw.notify()
        precondition(hw.mutes[202] == false && hw.muteWrites.last?.0 == 202)
        precondition(follow.maximum(for: "test-101") != nil)
        hw.mutes[202] = true; hw.notify()
        precondition(hw.mutes[101] == true) // already muted by user
        let beforeStop = hw.muteWrites.count
        let oldCallback = hw.callback
        follow.stop()
        oldCallback?()
        precondition(hw.callback == nil && hw.muteWrites.count == beforeStop && hw.mutes[101] == true)
        // Zero leader initializes to 100%; no division or forced mute.
        hw.current = 101; hw.volumes[101] = 0; hw.mutes[101] = false; hw.mutes[202] = false
        let fresh = AudioVolumeFollow(hardware: hw, defaults: UserDefaults(suiteName: suite + ".zero")!)
        fresh.start([101, 202])
        precondition(fresh.maximum(for: "test-202") == 1 && hw.volumes[202] == 0)
        hw.volumes[101] = 0.001; hw.notify()
        precondition(hw.volumes[202]! > 0)
        hw.missingMute = true; hw.volumes[101] = 0.5; hw.notify()
        precondition(fresh.status != nil && hw.volumes[202] == 0.5)
        hw.missingMute = false; hw.failMute = true; hw.mutes[101] = true; hw.notify()
        precondition(fresh.status != nil && hw.mutes[202] == false)
        hw.failMute = false; hw.failVolume = true; hw.volumes[101] = 0.4; hw.notify()
        precondition(fresh.status != nil)
        hw.failVolume = false; hw.mutes[101] = false; hw.notify()
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[202] == true)
        fresh.stop()
        precondition(hw.mutes[202] == false)
        UserDefaults.standard.removePersistentDomain(forName: suite + ".zero")
        print("Volume follow: PASS")
    }

    @MainActor
    private static func checkVolumeFollowMuteBugRepro() {
        let suite = "Sinkronayz.T07.repro.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hw = FakeVolumeHardware()
        hw.current = 101
        hw.uids = [101: "mac", 202: "grundig", 303: "grundig", 404: "other"]
        hw.volumes = [101: 0.8, 202: 0.6, 303: 0.6, 404: 0.5]
        hw.mutes = [101: false, 202: false, 303: true, 404: false]
        let follow = AudioVolumeFollow(hardware: hw, defaults: defaults)
        follow.start([101, 202])
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[202] == true)
        // Old ID 202 disappears; same UID returns as 303 while leader is now unmuted.
        hw.removed.insert(202)
        hw.mutes[101] = false
        follow.start([101, 303])
        precondition(hw.mutes[303] == false, "Reconnected same-UID follower stayed muted or refresh got stuck")
        hw.volumes[101] = 0.4; hw.notify()
        precondition(abs(hw.volumes[303]! - 0.3) < 0.0001, "Volume follow blocked by stale ownedMute")
        print("Volume follow mute release repro: PASS")
    }

    @MainActor
    private static func checkVolumeFollowEdgeCases() {
        let suite = "Sinkronayz.T07.edges.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Same UID returns with new ID while leader is STILL muted: keep ownership and unmute later.
        let hw = FakeVolumeHardware()
        hw.current = 101
        hw.uids = [101: "mac", 202: "grundig", 303: "grundig", 404: "other"]
        hw.volumes = [101: 0.8, 202: 0.6, 303: 0.6, 404: 0.5]
        hw.mutes = [101: false, 202: false, 303: true, 404: false]
        let follow = AudioVolumeFollow(hardware: hw, defaults: defaults)
        follow.start([101, 202])
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[202] == true)
        hw.removed.insert(202)
        let muteWritesBeforeReconnect = hw.muteWrites.count
        follow.start([101, 303])
        precondition(hw.mutes[303] == true && hw.muteWrites.count == muteWritesBeforeReconnect)
        precondition(follow.state.followerID == 303 && follow.state.followerUID == "grundig")
        hw.mutes[101] = false; hw.notify()
        precondition(hw.mutes[303] == false)

        // 2. Old ID disappears and returns as the LEADER: safely unmute it without touching the new follower.
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[303] == true)
        hw.removed.insert(303)
        hw.uids[505] = "grundig"; hw.volumes[505] = 0.7; hw.mutes[505] = true
        hw.current = 505; hw.mutes[101] = false
        follow.start([505, 101])
        precondition(hw.mutes[505] == false && hw.mutes[101] == false)

        // 3. Old ID disappears and a completely different UID is selected: do not touch it and keep following.
        hw.current = 101; hw.mutes[101] = false; hw.mutes[505] = false
        follow.start([101, 505])
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[505] == true)
        hw.removed.insert(505)
        hw.mutes[404] = true // user mute on unrelated speaker
        hw.mutes[101] = false
        hw.volumes[101] = 0.8
        let writesBeforeOther = hw.muteWrites.count
        follow.start([101, 404])
        precondition(hw.mutes[404] == true && hw.muteWrites.count == writesBeforeOther)
        hw.volumes[101] = 0.4; hw.notify()
        precondition(abs(hw.volumes[404]! - 0.25) < 0.0001)

        // 4. Old ID reused by a DIFFERENT device while same UID returns as a new ID: never touch reused ID.
        hw.mutes[101] = false; hw.mutes[404] = false
        hw.uids[606] = "grundig"; hw.volumes[606] = 0.4; hw.mutes[606] = false
        follow.start([101, 606])
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[606] == true)
        hw.uids[606] = "intruder" // reused ID holding a different speaker's user mute
        hw.uids[707] = "grundig"; hw.volumes[707] = 0.4; hw.mutes[707] = true
        hw.mutes[101] = false
        let intruderWritesBefore = hw.muteWrites.filter { $0.0 == 606 }.count
        follow.start([101, 707])
        precondition(hw.mutes[606] == true && hw.muteWrites.filter { $0.0 == 606 }.count == intruderWritesBefore)
        precondition(hw.mutes[707] == false)

        // 5. stop() with missing old ID reports clean status, then reconciles same UID on next start.
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[707] == true)
        hw.removed.insert(707)
        follow.stop()
        precondition(follow.status == nil && follow.state == AudioVolumeFollowState())
        hw.uids[808] = "grundig"; hw.volumes[808] = 0.4; hw.mutes[808] = true
        hw.mutes[101] = false
        follow.start([101, 808])
        precondition(hw.mutes[808] == false && follow.status == nil)

        // 6. Transient write error while device IS present keeps ownership and does not clobber on role switch.
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[808] == true)
        hw.failMute = true
        hw.current = 808 // role swap while 808 is present but setMute(false, 808) fails
        hw.notify()
        precondition(follow.status != nil && hw.mutes[808] == true && hw.mutes[101] == true)
        hw.mutes[101] = false; hw.notify()
        precondition(hw.mutes[101] == false) // did not steal ownership onto 101
        hw.failMute = false; hw.mutes[808] = false; hw.notify()
        precondition(follow.status == nil)
        hw.mutes[101] = false; hw.mutes[808] = true; hw.notify()
        precondition(hw.mutes[101] == true)
        hw.failMute = true
        follow.stop() // transient failure on stop keeps ownership and reports status
        precondition(follow.status != nil && hw.mutes[101] == true)
        hw.failMute = false
        follow.stop() // retry succeeds and clears mute & status
        precondition(follow.status == nil && hw.mutes[101] == false)

        // 7. Transient UID read error while device IS present retains ownership and does not block volume follow.
        hw.current = 101; hw.mutes[101] = false; hw.mutes[808] = false
        follow.start([101, 808])
        hw.mutes[101] = true; hw.notify()
        precondition(hw.mutes[808] == true)
        hw.failUID.insert(808)
        hw.mutes[101] = false
        follow.start([101, 404])
        precondition(follow.status != nil && hw.mutes[808] == true)
        hw.volumes[101] = 0.8; hw.notify()
        precondition(abs(hw.volumes[404]! - 0.5) < 0.0001)
        hw.failUID.remove(808)
        hw.notify()
        precondition(hw.mutes[808] == false && follow.status == nil)

        // 8. Quantized hardware readback does not cause a write loop.
        hw.quantizeVolumeReadback = { ($0 * 16).rounded() / 16 }
        hw.volumes[101] = 0.5; hw.notify()
        let quantizedWrites = hw.writes.count
        hw.notify(); hw.notify(); hw.notify()
        precondition(hw.writes.count == quantizedWrites)
        hw.quantizeVolumeReadback = nil

        // 9. Corrupt persisted maxima are ignored; 0% and 100% persist cleanly by UID.
        defaults.set(Float(1.5), forKey: "volumeFollow.maximum.corrupt")
        defaults.set(Float(-0.2), forKey: "volumeFollow.maximum.neg")
        defaults.set(Float.nan, forKey: "volumeFollow.maximum.nan")
        defaults.set("bad", forKey: "volumeFollow.maximum.str")
        precondition(follow.maximum(for: "corrupt") == nil)
        precondition(follow.maximum(for: "neg") == nil)
        precondition(follow.maximum(for: "nan") == nil)
        precondition(follow.maximum(for: "str") == nil)
        follow.setMaximum(0, for: "grundig")
        follow.setMaximum(1, for: "mac")
        let restored = AudioVolumeFollow(hardware: hw, defaults: defaults)
        precondition(restored.maximum(for: "grundig") == 0)
        precondition(restored.maximum(for: "mac") == 1)
        follow.stop()
        print("Volume follow edge cases: PASS (reconnect muted/leader/other, ID reuse, stop+reconnect, transient write/UID errors, quantized readback, UID persistence)")
    }

    @MainActor
    private static func checkEngineVolumeFollow() async throws {
        let suite = "Sinkronayz.T07.engine.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hw = FakeVolumeHardware()
        hw.current = 101
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: hw, volumeDefaults: defaults, worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { engine.shutdown() }
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        hw.onMuteWrite = { if !$0 { precondition(trace.activeCount == 0) } }
        let starts = trace.starts.count
        hw.mutes[101] = true; hw.notify()
        hw.volumes[101] = 0.3; hw.notify()
        engine.setFollowerMaximum(0.4, for: "test-202")
        precondition(trace.starts.count == starts && hw.mutes[202] == true)
        try engine.setFirstDelay(milliseconds: 20)
        try await waitUntil { engine.state == .running }
        precondition(hw.mutes[202] == true && hw.muteWrites.filter { !$0.1 }.isEmpty)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(hw.callback == nil && hw.mutes[202] == false)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(hw.mutes[202] == true)
        engine.selectedOutputBecameUnavailable()
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(hw.callback == nil && hw.mutes[202] == false)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(hw.mutes[202] == true)
        trace.prepareNext(failsStart: true)
        try engine.setFirstDelay(milliseconds: 35)
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(hw.callback == nil && hw.mutes[202] == false)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        engine.shutdown()
        precondition(hw.callback == nil && hw.mutes[202] == false)
        trace.prepareNext(cleanupFailures: 1)
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        engine.stop()
        try await waitUntil { if case .failed = engine.state { return true }; return false }
        precondition(hw.callback == nil && hw.mutes[202] == true && trace.activeCount == 1)
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(hw.mutes[202] == false && trace.activeCount == 0)
        print("Engine volume lifecycle: PASS")
    }

    @MainActor
    private static func checkEngineVolumeFollowStateAndUI() async throws {
        let suite = "Sinkronayz.T07.ui.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hw = FakeVolumeHardware()
        hw.current = 101
        hw.uids = [101: "mac-uid", 202: "bt-uid", 303: "bt-uid"]
        hw.volumes = [101: 0.8, 202: 0.6, 303: 0.2]
        let trace = EngineSessionTrace()
        let engine = AudioEngine(volumeHardware: hw, volumeDefaults: defaults, worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { engine.shutdown() }

        // Stopped: role and maximum are unknown (never misleading).
        precondition(engine.volumeFollowState == AudioVolumeFollowState())
        precondition(engine.volumeFollowStatus == nil)

        var publishedStates: [AudioVolumeFollowState] = []
        let cancellable = engine.$volumeFollowState.sink { publishedStates.append($0) }
        defer { cancellable.cancel() }

        // First Start computes initial maximum (0.6 / 0.8 = 0.75) and publishes automatically.
        engine.start(firstOutput: 101, secondOutput: 202)
        try await waitUntil { engine.state == .running }
        precondition(engine.volumeFollowState.leaderID == 101)
        precondition(engine.volumeFollowState.followerID == 202)
        precondition(engine.volumeFollowState.followerUID == "bt-uid")
        precondition(abs((engine.volumeFollowState.followerMaximum ?? -1) - 0.75) < 0.0001)
        precondition(publishedStates.contains { $0.followerID == 202 && $0.followerMaximum != nil })
        precondition(engine.volumeFollowStatus == nil)

        // Presentation & warning rules.
        precondition(AudioMaximumVolumePresentation.percent(from: 0.75) == 75)
        precondition(AudioMaximumVolumePresentation.percent(from: -1) == 0)
        precondition(AudioMaximumVolumePresentation.percent(from: 2) == 100)
        precondition(AudioMaximumVolumePresentation.scalar(from: 0) == 0)
        precondition(AudioMaximumVolumePresentation.scalar(from: 100) == 1)
        precondition(AudioMaximumVolumePresentation.zeroWarning(displayedPercent: 0, storedMaximum: 0) != nil)
        precondition(AudioMaximumVolumePresentation.zeroWarning(displayedPercent: 0, storedMaximum: 0.004)?.contains("%1") == true)
        precondition(AudioMaximumVolumePresentation.zeroWarning(displayedPercent: 1, storedMaximum: 0.01) == nil)
        precondition(AudioMaximumVolumePresentation.zeroWarning(displayedPercent: 75, storedMaximum: 0.75) == nil)

        // Numeric parsing & adjustment interaction checks.
        for (text, expected) in [("0", 0), ("1", 1), ("75", 75), ("100", 100), ("007", 7)] {
            precondition(AudioMaximumVolumeAdjustment.parse(text) == expected)
        }
        for invalid in ["", "-1", "+1", "1.5", "101", " 5", "abc", "١", "999999999999999"] {
            precondition(AudioMaximumVolumeAdjustment.parse(invalid) == nil)
        }

        let adjustment = AudioMaximumVolumeAdjustment()
        let startsBeforeUI = trace.starts.count
        let commit: @MainActor (Int) -> Void = { percent in
            engine.setFollowerMaximum(AudioMaximumVolumePresentation.scalar(from: percent), for: "bt-uid")
        }
        // Slider drag applies immediately without restarting the engine.
        adjustment.useSlider(rawValue: 50.4, current: 75, commit: commit)
        precondition(engine.volumeFollowState.followerMaximum == 0.5)
        precondition(abs((hw.volumes[202] ?? -1) - 0.4) < 0.0001)
        precondition(trace.starts.count == startsBeforeUI && engine.state == .running)
        // Enter commits valid value; late editText after close cannot resurrect editing.
        adjustment.beginTextEditing(current: 50)
        adjustment.editText("0")
        precondition(adjustment.finishTextEditing(commit: commit, discardInvalid: false))
        precondition(adjustment.draft == nil && engine.volumeFollowState.followerMaximum == 0 && hw.volumes[202] == 0)
        adjustment.editText("99")
        precondition(adjustment.draft == nil && engine.volumeFollowState.followerMaximum == 0)
        // Step respects lower bound 0 and increments cleanly.
        adjustment.step(-1, current: 0, commit: commit)
        precondition(engine.volumeFollowState.followerMaximum == 0)
        adjustment.step(1, current: 0, commit: commit)
        precondition(engine.volumeFollowState.followerMaximum == 0.01)
        // Invalid input on Enter stays editable; focus loss discards it without changing applied value.
        adjustment.beginTextEditing(current: 1)
        adjustment.editText("120")
        precondition(!adjustment.finishTextEditing(commit: commit, discardInvalid: false))
        precondition(adjustment.hasInvalidInput && adjustment.draft == "120" && engine.volumeFollowState.followerMaximum == 0.01)
        precondition(!adjustment.finishTextEditing(commit: commit, discardInvalid: true))
        precondition(adjustment.hasInvalidInput && adjustment.draft == nil && engine.volumeFollowState.followerMaximum == 0.01)
        // Escape discards without committing.
        adjustment.beginTextEditing(current: 1)
        adjustment.editText("80")
        adjustment.cancelTextEditing()
        precondition(adjustment.draft == nil && engine.volumeFollowState.followerMaximum == 0.01)
        // Valid focus loss commits immediately, and 100% bound works.
        adjustment.beginTextEditing(current: 1)
        adjustment.editText("100")
        precondition(adjustment.finishTextEditing(commit: commit, discardInvalid: true))
        precondition(engine.volumeFollowState.followerMaximum == 1 && abs((hw.volumes[202] ?? -1) - 0.8) < 0.0001)
        adjustment.step(1, current: 100, commit: commit)
        precondition(engine.volumeFollowState.followerMaximum == 1)
        // Slider handoff clears draft and invalid flag.
        adjustment.beginTextEditing(current: 100)
        adjustment.editText("bad")
        _ = adjustment.finishTextEditing(commit: commit, discardInvalid: false)
        adjustment.useSlider(rawValue: 42.6, current: 100, commit: commit)
        precondition(adjustment.draft == nil && !adjustment.hasInvalidInput && engine.volumeFollowState.followerMaximum == 0.43)
        precondition(trace.starts.count == startsBeforeUI && engine.state == .running)

        // Default output changes role automatically and computes the new follower's initial maximum.
        hw.current = 202; hw.notify()
        precondition(engine.volumeFollowState.leaderID == 202)
        precondition(engine.volumeFollowState.followerID == 101)
        precondition(engine.volumeFollowState.followerUID == "mac-uid")
        precondition(engine.volumeFollowState.followerMaximum != nil)
        precondition(trace.starts.count == startsBeforeUI)

        // Unselected default clears role and shows warning without failing the engine.
        hw.current = 999; hw.notify()
        precondition(engine.volumeFollowState == AudioVolumeFollowState())
        precondition(engine.volumeFollowStatus != nil && engine.state == .running)

        // Returning to 101 clears warning and restores bt-uid maximum.
        hw.current = 101; hw.notify()
        precondition(engine.volumeFollowStatus == nil && engine.volumeFollowState.followerMaximum == 0.43)

        // Non-fatal volume write warning is separate from engine failure and keeps the set maximum visible.
        hw.failVolume = true
        engine.setFollowerMaximum(0.25, for: "bt-uid")
        precondition(engine.volumeFollowStatus != nil && engine.state == .running)
        precondition(engine.volumeFollowState.followerMaximum == 0.25)
        hw.failVolume = false
        hw.volumes[101] = 0.4; hw.notify()
        precondition(engine.volumeFollowStatus == nil && abs((hw.volumes[202] ?? -1) - 0.1) < 0.0001)

        // Stop clears role state; restarting with a new ID for the same UID restores stored 25%.
        engine.stop()
        try await waitUntil { engine.state == .ready }
        precondition(engine.volumeFollowState == AudioVolumeFollowState() && engine.volumeFollowStatus == nil)

        // Fresh engine instance proves UserDefaults UID persistence (0.25 restored, not 0.2 / 0.4 = 0.5).
        let freshEngine = AudioEngine(volumeHardware: hw, volumeDefaults: defaults, worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { freshEngine.shutdown() }
        freshEngine.start(firstOutput: 101, secondOutput: 303)
        try await waitUntil { freshEngine.state == .running }
        precondition(freshEngine.volumeFollowState.followerID == 303)
        precondition(freshEngine.volumeFollowState.followerUID == "bt-uid")
        precondition(freshEngine.volumeFollowState.followerMaximum == 0.25)
        precondition(abs((hw.volumes[303] ?? -1) - 0.1) < 0.0001)

        // Missing initial volume leaves role known without fabricating a maximum value.
        let freshSuite = suite + ".novol"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        hw.removed.insert(101)
        let noVolEngine = AudioEngine(volumeHardware: hw, volumeDefaults: freshDefaults, worker: AudioEngineWorker { trace.make(queue: $0, handler: $1) })
        defer { noVolEngine.shutdown() }
        noVolEngine.start(firstOutput: 101, secondOutput: 303)
        try await waitUntil { noVolEngine.state == .running }
        precondition(noVolEngine.volumeFollowState.leaderID == 101 && noVolEngine.volumeFollowState.followerID == 303)
        precondition(noVolEngine.volumeFollowState.followerMaximum == nil && noVolEngine.volumeFollowStatus != nil)
        hw.removed.remove(101)
        print("Engine volume state and UI controls: PASS (role switch, initial max publication, UID restore, bounds, restart-free apply, warnings, numeric/slider interactions)")
    }
}
