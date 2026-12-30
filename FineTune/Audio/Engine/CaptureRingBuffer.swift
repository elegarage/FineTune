// FineTune/Audio/Engine/CaptureRingBuffer.swift
import Darwin
import Synchronization

/// Lock-free single-producer / single-consumer ring of interleaved Float32 frames, linking a
/// capture IOProc to an output IOProc that run on different aggregates.
///
/// The consumer keeps a fixed distance behind the producer. The two devices may follow slightly
/// different clocks (tens of ppm), so when that distance drifts the consumer reads up to 0.05%
/// faster or slower (inaudible) instead of dropping or repeating samples, which would click.
/// With identical clocks no correction ever starts and frames are copied bit-exact.
///
/// RT-safe: storage is allocated in `init`; `write` and `read` never allocate, lock or log.
nonisolated final class CaptureRingBuffer: @unchecked Sendable {
    /// Playback speed change while correcting drift.
    static let maxCorrection = 0.0005
    /// Distance error (frames) that starts / stops a correction.
    static let correctionStart = 48.0
    static let correctionStop = 8.0
    /// Distance above target (frames) past which the consumer jumps instead of correcting.
    static let maxExcess = 2048.0

    let channels: Int
    /// Frames kept between the consumer and the producer's estimated position.
    let targetDistance: Double

    private let sampleRate: Double
    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>

    // Shared: written by the producer, read by the consumer.
    private let writtenFrames = Atomic<Int>(0)
    private let writeTimeBits = Atomic<UInt64>(0)

    // Consumer-only state.
    private var isPrimed = false
    private var readFrame = 0
    private var readFraction = 0.0
    private var ratio = 1.0
    private var isSettling = false
    private var smoothedDistance = 0.0

    private let dropoutCounter = Atomic<Int>(0)
    /// Times the consumer lost sync after having started playing (diagnostics).
    var dropoutCount: Int { dropoutCounter.load(ordering: .relaxed) }

    /// - Parameters:
    ///   - channels: Interleaved channel count.
    ///   - sampleRate: Nominal rate shared by both sides.
    ///   - targetDistance: Frames to stay behind the producer. Must cover one producer block
    ///     plus scheduling jitter.
    ///   - capacity: Ring size in frames, rounded up to a power of two.
    init(channels: Int, sampleRate: Double, targetDistance: Int, capacity: Int = 16_384) {
        precondition(channels > 0 && sampleRate > 0 && targetDistance > 0)
        var size = 1
        while size < capacity { size <<= 1 }
        precondition(size > (targetDistance + Int(Self.maxExcess)) * 2)
        self.channels = channels
        self.sampleRate = sampleRate
        self.targetDistance = Double(targetDistance)
        self.capacity = size
        self.mask = size - 1
        storage = .allocate(capacity: size * channels)
        storage.initialize(repeating: 0, count: size * channels)
    }

    deinit { storage.deallocate() }

    /// Producer side. `time` is the current host time in seconds.
    func write(_ source: UnsafePointer<Float>, frames: Int, time: Double) {
        guard frames > 0, frames <= capacity / 4 else { return }
        let start = writtenFrames.load(ordering: .relaxed)
        let offset = start & mask
        let firstPart = min(frames, capacity - offset)
        let bytesPerFrame = channels * MemoryLayout<Float>.size
        memcpy(storage + offset * channels, source, firstPart * bytesPerFrame)
        if firstPart < frames {
            memcpy(storage, source + firstPart * channels, (frames - firstPart) * bytesPerFrame)
        }
        writeTimeBits.store(time.bitPattern, ordering: .relaxed)
        writtenFrames.store(start + frames, ordering: .releasing)
    }

    /// Consumer side. Always fills `destination`, with silence when no audio is ready.
    /// - Returns: `true` when captured audio was delivered.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, frames: Int, time: Double) -> Bool {
        guard frames > 0 else { return false }
        let written = writtenFrames.load(ordering: .acquiring)
        let writeTime = Double(bitPattern: writeTimeBits.load(ordering: .relaxed))

        // The producer advances in blocks: extrapolate its position so the measured distance is
        // continuous, rather than jumping by a block when the two callbacks slip past each other.
        let elapsed = min(max((time - writeTime) * sampleRate, 0), targetDistance)
        let producer = Double(written) + elapsed

        // Interpolation looks two frames ahead, and a fast read may consume a few extra.
        let lookahead = Int(Double(frames) * Self.maxCorrection) + 3

        if !isPrimed {
            let start = Int(producer - targetDistance) - frames
            guard written > 0, start >= 1, start + frames + lookahead <= written else {
                return silence(destination, frames)
            }
            readFrame = start
            readFraction = 0
            ratio = 1
            isSettling = false
            smoothedDistance = targetDistance
            isPrimed = true
        }

        let distance = producer - (Double(readFrame + frames) + readFraction)
        guard readFrame + frames + lookahead <= written, distance <= targetDistance + Self.maxExcess else {
            isPrimed = false
            dropoutCounter.add(1, ordering: .relaxed)
            return silence(destination, frames)
        }

        updateCorrection(distance: distance)
        if ratio == 1, readFraction == 0 {
            copy(into: destination, frames: frames)
        } else {
            interpolate(into: destination, frames: frames)
        }
        return true
    }

    private func updateCorrection(distance: Double) {
        smoothedDistance += 0.05 * (distance - smoothedDistance)
        let error = smoothedDistance - targetDistance
        if ratio == 1 {
            if abs(error) > Self.correctionStart {
                ratio = error > 0 ? 1 + Self.maxCorrection : 1 - Self.maxCorrection
            }
        } else if abs(error) < Self.correctionStop || (error > 0) != (ratio > 1) {
            isSettling = true
        }
    }

    private func copy(into destination: UnsafeMutablePointer<Float>, frames: Int) {
        let offset = readFrame & mask
        let firstPart = min(frames, capacity - offset)
        let bytesPerFrame = channels * MemoryLayout<Float>.size
        memcpy(destination, storage + offset * channels, firstPart * bytesPerFrame)
        if firstPart < frames {
            memcpy(destination + firstPart * channels, storage, (frames - firstPart) * bytesPerFrame)
        }
        readFrame += frames
    }

    /// Catmull-Rom interpolation between the four frames around the read position.
    private func interpolate(into destination: UnsafeMutablePointer<Float>, frames: Int) {
        for frame in 0..<frames {
            let t = Float(readFraction)
            let i0 = ((readFrame - 1) & mask) * channels
            let i1 = (readFrame & mask) * channels
            let i2 = ((readFrame + 1) & mask) * channels
            let i3 = ((readFrame + 2) & mask) * channels
            for ch in 0..<channels {
                let a = storage[i0 + ch], b = storage[i1 + ch], c = storage[i2 + ch], d = storage[i3 + ch]
                let slope = c - a
                let curve = 2 * a - 5 * b + 4 * c - d
                let cubic = 3 * (b - c) + d - a
                destination[frame * channels + ch] = b + 0.5 * t * (slope + t * (curve + t * cubic))
            }

            readFraction += ratio
            let whole = Int(readFraction)
            readFrame += whole
            readFraction -= Double(whole)

            // End a correction only when crossing a whole frame, so playback returns to exact
            // copies without a sub-sample jump.
            // Slow reads wrap just below the next frame (whole == 0), fast ones just above it (2).
            if isSettling, whole != 1 {
                if whole == 0 { readFrame += 1 }
                readFraction = 0
                ratio = 1
                isSettling = false
            }
        }
    }

    private func silence(_ destination: UnsafeMutablePointer<Float>, _ frames: Int) -> Bool {
        memset(destination, 0, frames * channels * MemoryLayout<Float>.size)
        return false
    }
}
