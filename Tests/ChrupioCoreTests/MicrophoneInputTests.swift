import AVFoundation
import XCTest
@testable import ChrupioCore

/// Microphones with three or more channels (audio interfaces) are mixed to mono before the ring.
final class MicrophoneInputTests: XCTestCase {
    private let rate = 48_000.0

    private func format(_ channels: Int, interleaved: Bool = false) throws -> AVAudioFormat {
        if channels <= 2 {
            return try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                               channels: AVAudioChannelCount(channels), interleaved: interleaved))
        }
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: interleaved, channelLayout: layout)
    }

    private func buffer(_ format: AVAudioFormat, frames: Int, _ value: (_ channel: Int, _ frame: Int) -> Float) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = Int(format.channelCount)
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for channel in 0..<channels {
            for frame in 0..<frames {
                let data = try XCTUnwrap(list[format.isInterleaved ? 0 : channel].mData).assumingMemoryBound(to: Float.self)
                data[format.isInterleaved ? frame * channels + channel : frame] = value(channel, frame)
            }
        }
        return buffer
    }

    private func sine(_ frame: Int, amplitude: Float = 0.5) -> Float {
        amplitude * Float(sin(2 * Double.pi * 440 * Double(frame) / rate))
    }

    /// What reaches the ring, as raw interleaved samples.
    private func ringSamples(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        let input = try XCTUnwrap(MicrophoneInput(buffer.format), "\(buffer.format.channelCount) channels")
        let channels = Int(input.ringFormat.channelCount)
        let frames = Int(buffer.frameLength)
        let ring = SampleRing(channels: channels, capacity: frames)
        input.write(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList), frames: frames, to: ring)
        XCTAssertEqual(ring.dropped, 0)
        var out = [Float](repeating: 0, count: frames * channels)
        let read = out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxFrames: frames) }
        XCTAssertEqual(read, frames)
        return out
    }

    /// Through the ring, its drain and the resampler, as in a recording.
    private func recorded(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        let input = try XCTUnwrap(MicrophoneInput(buffer.format), "\(buffer.format.channelCount) channels")
        let resampler = try Resampler(from: input.ringFormat)
        var samples: [Float] = []
        let drain = try XCTUnwrap(RingDrain(format: input.ringFormat) { out, _ in samples += resampler.convert(out) })
        input.write(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList), frames: Int(buffer.frameLength), to: drain.ring)
        drain.drainNow()
        return samples
    }

    private func decibels(_ level: Float, below reference: Float) -> Float { 20 * log10(level / reference) }

    func testAVoiceOnAnyChannelKeepsItsLevel() throws {
        let frames = 24_000
        let reference = WAVFile.rms(try recorded(buffer(format(1), frames: frames) { _, frame in sine(frame) }))
        XCTAssertGreaterThan(reference, 0.1)
        for channels in [3, 4, 6, 8, 16] {
            for interleaved in [false, true] {
                for active in 0..<channels {
                    let input = try buffer(format(channels, interleaved: interleaved), frames: frames) { channel, frame in
                        channel == active ? sine(frame) : 0
                    }
                    let level = WAVFile.rms(try recorded(input))
                    XCTAssertEqual(decibels(level, below: reference), 0, accuracy: 3,
                                   "channel \(active + 1) of \(channels), interleaved: \(interleaved)")
                }
            }
        }
    }

    func testQuietNoiseOnTheOtherChannelsDoesNotLowerTheVoice() throws {
        var seed: UInt64 = 7
        func noise() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(seed >> 40) / Float(1 << 24) * 2 - 1) * 0.005
        }
        let frames = 24_000
        let reference = WAVFile.rms(try recorded(buffer(format(1), frames: frames) { _, frame in sine(frame) }))
        let input = try buffer(format(16), frames: frames) { channel, frame in channel == 9 ? sine(frame) : noise() }
        XCTAssertEqual(decibels(WAVFile.rms(try recorded(input)), below: reference), 0, accuracy: 3)
    }

    func testFullScaleOnEveryChannelDoesNotClip() throws {
        for channels in [4, 8, 16] {
            let input = try buffer(format(channels), frames: 4_096) { _, frame in sine(frame, amplitude: 1) }
            let samples = try ringSamples(input)
            XCTAssertEqual(samples.count, 4_096, "mono")
            XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 2, 1.0001, "\(channels) channels")
            XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.9, "\(channels) channels")
        }
    }

    func testOppositePhasesDoNotCancelOut() throws {
        let input = try buffer(format(4), frames: 24_000) { channel, frame in
            channel == 0 ? sine(frame) : channel == 1 ? -sine(frame) : 0
        }
        let reference = WAVFile.rms(try recorded(buffer(format(1), frames: 24_000) { _, frame in sine(frame) }))
        XCTAssertEqual(decibels(WAVFile.rms(try recorded(input)), below: reference), 0, accuracy: 3)
    }

    func testAVoiceMovingToAnotherChannelStaysAudibleWithoutJumpsOrClipping() throws {
        // Switches channel at a block edge, where the sine isn't at zero.
        let frames = 1_024 * 20, change = 1_024 * 10
        let input = try buffer(format(8), frames: frames) { channel, frame in
            channel == (frame < change ? 1 : 6) ? sine(frame, amplitude: 1) : 0
        }
        let samples = try ringSamples(input)
        XCTAssertEqual(samples.count, frames)
        XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 2, 1.0001)
        XCTAssertGreaterThan(WAVFile.rms(Array(samples[(change + 480)...])), 0.6)
        // After the change, the new weights ramp in: the first new-channel sample is nearly silent.
        XCTAssertLessThan(abs(samples[change]), 0.01)
    }

    func testSilenceStaysDigitalZeroAndBadSamplesAreDropped() throws {
        let silent = try ringSamples(buffer(format(4), frames: 2_048) { _, _ in 0 })
        XCTAssertEqual(silent.count, 2_048)
        XCTAssertTrue(silent.allSatisfy { $0 == 0 }, "the broken-mic check needs exact zeros")
        let bad = try ringSamples(buffer(format(4), frames: 2_048) { channel, frame in
            channel == 2 ? (frame % 2 == 0 ? .nan : .infinity) : channel == 0 ? sine(frame) : 0
        })
        XCTAssertTrue(bad.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(WAVFile.rms(bad), 0.3)
    }

    func testOneAndTwoChannelsAreUnchanged() throws {
        for channels in [1, 2] {
            let input = try buffer(format(channels), frames: 100) { channel, frame in Float(channel * 1_000 + frame) }
            let expected = (0..<100).flatMap { frame in (0..<channels).map { Float($0 * 1_000 + frame) } }
            XCTAssertEqual(try ringSamples(input), expected)
        }
    }

    func testBuffersLongerThanOneBlockKeepEveryFrame() throws {
        for frames in [1, 1_023, 1_024, 1_025, 9_999] {
            let input = try buffer(format(6), frames: frames) { channel, frame in channel == 4 ? sine(frame + 1) : 0 }
            let samples = try ringSamples(input)
            XCTAssertEqual(samples.count, frames)
            for frame in 0..<frames { XCTAssertEqual(samples[frame], sine(frame + 1), accuracy: 0.0001) }
        }
    }
}
