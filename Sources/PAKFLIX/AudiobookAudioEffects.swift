import AVFoundation
import MediaToolbox
import Synchronization

struct AudiobookAudioLevels: Equatable {
    let left: Float
    let right: Float
}

final class AudiobookAudioEffects: @unchecked Sendable {
    private let publishedLevels = Atomic<UInt64>(0)
    let leveling = Atomic<Bool>(false)
    // The audio tap owns these fields from prepare through process.
    private var channels = 0
    private var planar = false
    private var supported = false
    private var gain: Float = 1
    private var envelope: Float = 0
    private var sampleRate: Float = 48_000

    var levels: AudiobookAudioLevels? {
        let bits = publishedLevels.load(ordering: .relaxed)
        guard bits != 0 else { return nil }
        return AudiobookAudioLevels(left: Float(bitPattern: UInt32(truncatingIfNeeded: bits)),
                                    right: Float(bitPattern: UInt32(bits >> 32)))
    }

    func mix(track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, info, storage in
                if let info {
                    _ = Unmanaged<AudiobookAudioEffects>.fromOpaque(info).retain()
                    storage.pointee = info
                }
            },
            finalize: { tap in
                Unmanaged<AudiobookAudioEffects>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let processor = Unmanaged<AudiobookAudioEffects>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                processor.prepare(format.pointee)
            },
            unprepare: { tap in
                let processor = Unmanaged<AudiobookAudioEffects>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                processor.publishedLevels.store(0, ordering: .relaxed)
            },
            process: { tap, requested, _, buffers, frames, flags in
                guard MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flags, nil, frames) == noErr else {
                    frames.pointee = 0
                    return
                }
                let processor = Unmanaged<AudiobookAudioEffects>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                processor.process(UnsafeMutableAudioBufferListPointer(buffers), frames: frames.pointee)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
              let tap else { return nil }
        let input = AVMutableAudioMixInputParameters(track: track)
        input.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [input]
        return mix
    }

    func prepare(_ format: AudioStreamBasicDescription) {
        channels = Int(format.mChannelsPerFrame)
        planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        supported = (1...2).contains(channels) && format.mFormatID == kAudioFormatLinearPCM
            && format.mBitsPerChannel == 32 && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
            && format.mBytesPerFrame == UInt32(MemoryLayout<Float>.stride * (planar ? 1 : channels))
            && format.mSampleRate.isFinite && format.mSampleRate > 0
        if supported { sampleRate = Float(format.mSampleRate) }
        gain = 1
        envelope = 0
        publishedLevels.store(0, ordering: .relaxed)
    }

    func process(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard supported, frames > 0, buffers.count == (planar ? channels : 1) else { return }
        let samplesPerBuffer = planar ? frames : frames * channels
        for buffer in buffers {
            guard buffer.mData != nil, Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride >= samplesPerBuffer else { return }
        }
        var left: Float = 0
        var right: Float = 0
        var peak: Float = 0
        for (channel, buffer) in buffers.enumerated() {
            guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            for index in 0..<samplesPerBuffer {
                let sample = samples[index]
                if planar ? channel == 0 : index % channels == 0 { left += sample * sample }
                else { right += sample * sample }
                peak = max(peak, abs(sample))
            }
        }
        left = sqrt(left / Float(frames))
        right = channels == 1 ? left : sqrt(right / Float(frames))
        let bits = UInt64(right.isFinite ? max(.leastNormalMagnitude, right).bitPattern : 0) << 32 | UInt64(left.isFinite ? left.bitPattern : 0)
        publishedLevels.store(bits, ordering: .relaxed)

        let originalGain = gain
        if leveling.load(ordering: .relaxed) {
            let average = max(left, right)
            let seconds = Float(frames) / sampleRate
            let timeConstant: Float = average > envelope ? 0.14 : 1.2
            envelope += (average - envelope) * (1 - exp(-seconds / timeConstant))
            // Limit makeup gain and leave silence and room tone alone.
            let desired: Float = envelope > 0.012 ? max(0.65, min(2, 0.13 / envelope)) : 1
            gain += (desired - gain) * (1 - exp(-seconds / 0.25))
        } else { gain = 1 }
        if originalGain == 1, gain == 1 { return }
        let headroom: Float = peak > 0 ? 0.95 / peak : .infinity
        for buffer in buffers {
            guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            let stride = planar ? 1 : channels
            for index in 0..<samplesPerBuffer {
                let progress = Float(index / stride + 1) / Float(frames)
                samples[index] *= min(headroom, originalGain + (gain - originalGain) * progress)
            }
        }
    }
}
