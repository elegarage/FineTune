// FineTune/Audio/Engine/TapCaptureBridge.swift
import AudioToolbox
import os

/// Captures a process tap on its own aggregate and hands the audio to an output IOProc running
/// on another one.
///
/// When a tap shares an aggregate with a Bluetooth output, the HAL delays the tap by the output's
/// reported latency (150–250 ms over A2DP). Video players already compensate for that latency
/// once, so sound trails the picture. A tap-only aggregate reports no such latency.
/// The output device must not be set as its clock either: that brings the delay back.
nonisolated final class TapCaptureBridge: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.finetuneapp.FineTune", category: "TapCaptureBridge")

    /// Small capture blocks: the consumer has to stay at least one block behind.
    private static let captureBlockFrames = 128
    /// Extra distance absorbing callback scheduling jitter (5.8 ms at 44.1 kHz).
    private static let jitterMarginFrames = 256
    private static let maxOutputFrames = 4096

    private let ring: CaptureRingBuffer
    private let scratch: UnsafeMutablePointer<Float>
    private let bufferList: UnsafeMutableAudioBufferListPointer
    private let secondsPerTick: Double
    private var aggregateID: AudioObjectID = .unknown
    private var procID: AudioDeviceIOProcID?

    /// Creates the capture aggregate and starts capturing.
    /// - Parameters:
    ///   - tapID: The process tap. Ownership stays with the caller.
    ///   - tapUUID: UUID of the tap's description.
    ///   - sampleRate: The output's nominal rate; capture has to run at the same one.
    ///   - name: Aggregate name. Keep the "FineTune-" prefix so orphan cleanup finds it.
    @MainActor
    init(tapID: AudioObjectID, tapUUID: UUID, sampleRate: Double, name: String, queue: DispatchQueue) throws {
        let channels = Int(try tapID.readAudioTapStreamBasicDescription().mChannelsPerFrame)
        guard channels > 0, sampleRate > 0 else { throw BridgeError.unsupportedFormat }

        ring = CaptureRingBuffer(
            channels: channels,
            sampleRate: sampleRate,
            targetDistance: Self.captureBlockFrames + Self.jitterMarginFrames
        )
        scratch = .allocate(capacity: Self.maxOutputFrames * channels)
        scratch.initialize(repeating: 0, count: Self.maxOutputFrames * channels)
        bufferList = AudioBufferList.allocate(maximumBuffers: 1)
        bufferList[0] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: 0, mData: scratch)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000

        do {
            try start(tapUUID: tapUUID, sampleRate: sampleRate, name: name, queue: queue)
        } catch {
            destroy()
            throw error
        }
    }

    deinit {
        scratch.deallocate()
        free(bufferList.unsafeMutablePointer)
    }

    @MainActor
    private func start(tapUUID: UUID, sampleRate: Double, name: String, queue: DispatchQueue) throws {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: false,
                    kAudioSubTapUIDKey: tapUUID.uuidString
                ]
            ]
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID))
        CrashGuard.trackDevice(aggregateID)
        guard aggregateID.waitUntilReady(timeout: 2.0) else { throw BridgeError.notReady }

        try matchSampleRate(sampleRate)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var blockFrames = UInt32(Self.captureBlockFrames)
        try check(AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &blockFrames))

        let ring = self.ring
        let secondsPerTick = self.secondsPerTick
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { @Sendable _, inInputData, _, _, _ in
            let buffer = inInputData.pointee.mBuffers
            guard let data = buffer.mData, Int(buffer.mNumberChannels) == ring.channels else { return }
            ring.write(
                data.assumingMemoryBound(to: Float.self),
                frames: Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * ring.channels),
                time: Double(mach_absolute_time()) * secondsPerTick
            )
        })
        try check(AudioDeviceStart(aggregateID, procID))
        Self.logger.info("Separate capture started: \(ring.channels) ch at \(sampleRate) Hz")
    }

    /// A stereo mixdown tap defaults to 48 kHz; the HAL resamples it once the aggregate's rate is
    /// set. The change is asynchronous, so wait for it.
    @MainActor
    private func matchSampleRate(_ sampleRate: Double) throws {
        if try aggregateID.readNominalSampleRate() == sampleRate { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate = sampleRate
        try check(AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &rate))
        let deadline = CFAbsoluteTimeGetCurrent() + 0.5
        while CFAbsoluteTimeGetCurrent() < deadline {
            if try aggregateID.readNominalSampleRate() == sampleRate { return }
            CFRunLoopRunInMode(.defaultMode, 0.01, false)
        }
        throw BridgeError.sampleRateMismatch
    }

    /// Returns the next `frames` of captured audio as an input buffer list, silent when none is
    /// ready. RT-safe. Call only from the output IOProc; valid until the next call.
    func pull(frames: Int) -> UnsafePointer<AudioBufferList> {
        let count = min(frames, Self.maxOutputFrames)
        ring.read(into: scratch, frames: count, time: Double(mach_absolute_time()) * secondsPerTick)
        bufferList[0].mDataByteSize = UInt32(count * ring.channels * MemoryLayout<Float>.size)
        return bufferList.unsafePointer
    }

    /// Stops capture and destroys the aggregate. Blocks until the current IO cycle completes.
    /// Must run before the process tap is destroyed. Safe to call multiple times.
    func destroy() {
        guard aggregateID.isValid else { return }
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        CrashGuard.untrackDevice(aggregateID)
        let err = AudioHardwareDestroyAggregateDevice(aggregateID)
        if err != noErr {
            Self.logger.error("Failed to destroy capture aggregate \(self.aggregateID): OSStatus \(err)")
        }
        aggregateID = .unknown
        Self.logger.info("Separate capture stopped after \(self.ring.dropoutCount) dropout(s)")
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw BridgeError.coreAudio(status) }
    }

    enum BridgeError: Error {
        case unsupportedFormat
        case notReady
        case sampleRateMismatch
        case coreAudio(OSStatus)
    }
}
