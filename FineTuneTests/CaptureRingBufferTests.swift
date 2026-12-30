// FineTuneTests/CaptureRingBufferTests.swift
//
// Simulates a capture IOProc and an output IOProc with independent clocks and wake-up jitter,
// and checks what the output side receives.

import Testing
import Foundation
@testable import FineTune

private let rate = 44_100.0
private let captureBlock = 128
private let outputBlock = 512
private let target = 384

/// Runs both sides over a mono 440 Hz sine for `seconds` and returns the output samples.
/// - Parameters:
///   - driftPPM: How much faster the capture clock runs than the output clock.
///   - jitter: Maximum random callback lateness, in seconds.
private func simulate(
    ring: CaptureRingBuffer, seconds: Double, driftPPM: Double = 0, jitter: Double = 0,
    outputPhase: Double = 0.0013
) -> [Float] {
    var generator = SeededGenerator(state: 42)
    var output: [Float] = []
    var input = [Float](repeating: 0, count: captureBlock)
    var block = [Float](repeating: 0, count: outputBlock)
    let captureRate = rate * (1 + driftPPM / 1_000_000)
    var writes = 0, reads = 0
    func late() -> Double { jitter == 0 ? 0 : Double.random(in: 0...jitter, using: &generator) }
    var nextWrite = 0.0, nextRead = outputPhase

    while Double(reads * outputBlock) / rate < seconds {
        if nextWrite <= nextRead {
            for i in 0..<captureBlock {
                input[i] = Float(sin(2 * .pi * 440 * Double(writes * captureBlock + i) / rate))
            }
            ring.write(input, frames: captureBlock, time: nextWrite)
            writes += 1
            nextWrite = Double(writes * captureBlock) / captureRate + late()
        } else {
            ring.read(into: &block, frames: outputBlock, time: nextRead)
            output.append(contentsOf: block)
            reads += 1
            nextRead = outputPhase + Double(reads * outputBlock) / rate + late()
        }
    }
    return output
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 32)
    }
}

/// Largest second difference: a sine has a small, known maximum, and any click exceeds it.
private func roughness(_ samples: ArraySlice<Float>) -> Float {
    let s = Array(samples)
    return (1..<(s.count - 1)).reduce(0) { max($0, abs(s[$1 + 1] - 2 * s[$1] + s[$1 - 1])) }
}

private let sineRoughness = Float(pow(2 * .pi * 440 / rate, 2))

@Suite("CaptureRingBuffer")
struct CaptureRingBufferTests {
    @Test("Outputs silence until enough audio is captured")
    func silenceBeforePriming() {
        let ring = CaptureRingBuffer(channels: 2, sampleRate: rate, targetDistance: target)
        var out = [Float](repeating: 1, count: 1024)
        #expect(!ring.read(into: &out, frames: 512, time: 0))
        #expect(out.allSatisfy { $0 == 0 })
        #expect(ring.dropoutCount == 0)
    }

    @Test("Identical clocks: bit-exact copy, no dropout")
    func identicalClocks() throws {
        let ring = CaptureRingBuffer(channels: 1, sampleRate: rate, targetDistance: target)
        let out = simulate(ring: ring, seconds: 20, jitter: 0.001)
        #expect(ring.dropoutCount == 0)
        let start = try #require(out.firstIndex { $0 != 0 }) + 1
        let source = (0..<(captureBlock * 40)).map { Float(sin(2 * .pi * 440 * Double($0) / rate)) }
        let head = Array(out[start..<(start + 64)])
        let offset = try #require((0..<(source.count - 64)).first { Array(source[$0..<($0 + 64)]) == head })
        let tail = out.count - 1
        let expected = Float(sin(2 * .pi * 440 * Double(tail - start + offset) / rate))
        #expect(out[tail] == expected)
    }

    @Test("Clock drift is absorbed without dropout or click", arguments: [-100.0, -50, 0.5, 50, 100])
    func drift(ppm: Double) throws {
        let ring = CaptureRingBuffer(channels: 1, sampleRate: rate, targetDistance: target)
        let out = simulate(ring: ring, seconds: 120, driftPPM: ppm, jitter: 0.001)
        #expect(ring.dropoutCount == 0)
        let start = try #require(out.firstIndex { $0 != 0 }) + 1
        #expect(roughness(out[start...]) < sineRoughness * 1.2)
    }

    @Test("Recovers after the capture side stalls")
    func recoversFromStall() {
        let ring = CaptureRingBuffer(channels: 1, sampleRate: rate, targetDistance: target)
        var out = [Float](repeating: 0, count: outputBlock)
        let input = [Float](repeating: 0.5, count: captureBlock)
        for i in 0..<20 { ring.write(input, frames: captureBlock, time: Double(i * captureBlock) / rate) }
        let stall = Double(20 * captureBlock) / rate
        #expect(ring.read(into: &out, frames: outputBlock, time: stall))
        #expect(!ring.read(into: &out, frames: outputBlock, time: stall + 1))
        #expect(ring.dropoutCount == 1)
        for i in 0..<20 { ring.write(input, frames: captureBlock, time: stall + 2 + Double(i * captureBlock) / rate) }
        #expect(ring.read(into: &out, frames: outputBlock, time: stall * 2 + 2))
        #expect(out.allSatisfy { $0 == 0.5 })
    }

    @Test("Catches up to the target distance after the output side stalls")
    func dropsExcess() {
        let ring = CaptureRingBuffer(channels: 1, sampleRate: rate, targetDistance: target)
        var out = [Float](repeating: 0, count: outputBlock)
        var frame = 0
        func write(blocks: Int) {
            for _ in 0..<blocks {
                let input = (0..<captureBlock).map { Float(frame + $0) }
                ring.write(input, frames: captureBlock, time: Double(frame) / rate)
                frame += captureBlock
            }
        }
        write(blocks: 20)
        #expect(ring.read(into: &out, frames: outputBlock, time: Double(frame - captureBlock) / rate))
        write(blocks: 60)
        let now = Double(frame - captureBlock) / rate
        #expect(!ring.read(into: &out, frames: outputBlock, time: now))
        #expect(ring.read(into: &out, frames: outputBlock, time: now))
        #expect(out.last == Float(frame - target - 1))
    }
}
