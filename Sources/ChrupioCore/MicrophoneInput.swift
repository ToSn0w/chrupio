import AVFoundation

/// What the microphone's tap writes to its ring, and the format the ring holds. One or two channels go in as they
/// are. More are mixed to mono first: AVAudioFormat has no plain format for them, and the converter's downmix of a
/// discrete layout is silent.
final class MicrophoneInput: @unchecked Sendable {
    /// Interleaved Float32 at the microphone's rate.
    let ringFormat: AVAudioFormat
    private let mixer: MonoMixer?

    /// Nil when the microphone's format can't be recorded.
    init?(_ input: AVAudioFormat) {
        let channels = input.channelCount
        guard input.commonFormat == .pcmFormatFloat32, channels > 0,
              let ringFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate,
                                             channels: channels > 2 ? 1 : channels, interleaved: true) else { return nil }
        self.ringFormat = ringFormat
        mixer = channels > 2 ? MonoMixer(channels: Int(channels)) : nil
    }

    /// Runs on the tap's thread: no allocation, lock or wait. One caller at a time.
    func write(_ list: UnsafeMutableAudioBufferListPointer, frames: Int, to ring: SampleRing) {
        if let mixer { mixer.write(list, frames: frames, to: ring) } else { ring.write(list, frames: frames) }
    }
}

/// Mixes three or more channels to mono. A plain average cuts a voice on one of 16 channels by 24 dB, and a plain sum
/// clips. So each channel's weight is its share of the power, a block at a time. The weights are never negative and
/// add up to 1, also while they change, so the mix never exceeds the loudest input.
final class MonoMixer: @unchecked Sendable {
    static let blockFrames = 1_024
    /// New weights are reached over this many frames, so a change doesn't click.
    static let rampFrames = 480
    /// Below this share of the loudest channel's power, the channels cancel out and only the loudest is used.
    static let cancelled: Float = 0.1

    private let channels: Int
    // Allocated once: the tap's thread must not allocate.
    private let weights: UnsafeMutablePointer<Float>
    private let target: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Float>
    private let mono: UnsafeMutablePointer<Float>
    private var hasWeights = false

    init(channels: Int) {
        self.channels = channels
        weights = .allocate(capacity: channels)
        target = .allocate(capacity: channels)
        power = .allocate(capacity: channels)
        mono = .allocate(capacity: Self.blockFrames)
        weights.initialize(repeating: 0, count: channels)
        target.initialize(repeating: 0, count: channels)
        power.initialize(repeating: 0, count: channels)
        mono.initialize(repeating: 0, count: Self.blockFrames)
    }

    deinit {
        weights.deallocate()
        target.deallocate()
        power.deallocate()
        mono.deallocate()
    }

    func write(_ list: UnsafeMutableAudioBufferListPointer, frames: Int, to ring: SampleRing) {
        var start = 0
        while start < frames {
            let count = min(Self.blockFrames, frames - start)
            mix(list, start: start, count: count)
            var output = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(count * MemoryLayout<Float>.size), mData: mono))
            withUnsafeMutablePointer(to: &output) { ring.write(UnsafeMutableAudioBufferListPointer($0), frames: count) }
            start += count
        }
    }

    /// The channel's first sample and the distance to its next one; nil when the buffer doesn't have the channel.
    private func samples(_ list: UnsafeMutableAudioBufferListPointer, _ channel: Int) -> (UnsafeMutablePointer<Float>, Int)? {
        if list.count == 1 {
            let step = Int(list[0].mNumberChannels)
            guard channel < step, let data = list[0].mData else { return nil }
            return (data.assumingMemoryBound(to: Float.self) + channel, step)
        }
        guard channel < list.count, let data = list[channel].mData else { return nil }
        return (data.assumingMemoryBound(to: Float.self), 1)
    }

    private func mix(_ list: UnsafeMutableAudioBufferListPointer, start: Int, count: Int) {
        var total: Float = 0
        var loudest = 0
        for channel in 0..<channels {
            var sum: Float = 0
            if let (data, step) = samples(list, channel) {
                for frame in 0..<count {
                    let value = data[(start + frame) * step]
                    if value.isFinite { sum += value * value }
                }
            }
            // A sum too large for Float comes from damaged samples: leave the channel out.
            power[channel] = sum.isFinite ? sum : 0
            total += power[channel]
            if power[channel] > power[loudest] { loudest = channel }
        }

        if total > 0, total.isFinite {
            for channel in 0..<channels { target[channel] = power[channel] / total }
            add(list, start: start, count: count, from: target, ramp: 0)
            var mixed: Float = 0
            for frame in 0..<count { mixed += mono[frame] * mono[frame] }
            if mixed < power[loudest] * Self.cancelled {
                for channel in 0..<channels { target[channel] = channel == loudest ? 1 : 0 }
            }
            if !hasWeights {
                // The first sound: there is nothing to change from.
                weights.update(from: target, count: channels)
                hasWeights = true
            }
        } else {
            // Silence says nothing about where the next voice will be.
            target.update(from: weights, count: channels)
        }
        add(list, start: start, count: count, from: weights, ramp: min(Self.rampFrames, count))
        weights.update(from: target, count: channels)
    }

    /// Fills `mono` with the channels, weighted from `from` to `target` over the first `ramp` frames.
    private func add(_ list: UnsafeMutableAudioBufferListPointer, start: Int, count: Int,
                     from: UnsafeMutablePointer<Float>, ramp: Int) {
        mono.update(repeating: 0, count: count)
        for channel in 0..<channels {
            let first = from[channel], last = target[channel]
            guard first != 0 || last != 0, let (data, step) = samples(list, channel) else { continue }
            for frame in 0..<count {
                let value = data[(start + frame) * step]
                guard value.isFinite else { continue }
                let weight = frame < ramp ? first + (last - first) * Float(frame) / Float(ramp) : last
                mono[frame] += weight * value
            }
        }
    }
}
