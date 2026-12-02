import Foundation
import AVFoundation
import MediaToolbox

enum VolumeNormalization: String, CaseIterable, Identifiable {
    case off = "Off", track = "Track", album = "Album"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .track: "By song"
        case .album: "By album"
        }
    }
    func adjustment(for item: MusicItem) -> Double? {
        guard self != .off else { return nil }
        let value = self == .album ? item.albumNormalizationGain ?? item.normalizationGain : item.normalizationGain
        guard let value, value.isFinite, abs(value) <= 60 else { return nil }
        return min(12, value)
    }
}

/// Render-thread state. Gain is immutable; the limiter envelope is only touched by tap callbacks.
final class NormalizationDSP {
    let gain: Float
    let onPrepared: ((Bool) -> Void)?
    private var limiter: Float = 1
    private var release: Float = 0
    private var supported = false
    init(decibels: Double, onPrepared: ((Bool) -> Void)? = nil) {
        gain = Float(pow(10, decibels / 20))
        self.onPrepared = onPrepared
    }
    func prepare(_ format: AudioStreamBasicDescription) {
        supported = format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
        release = Float(exp(-1 / (max(1, format.mSampleRate) * 0.1)))
        limiter = 1
        onPrepared?(supported)
    }
    /// Linked-channel peak limiting prevents boosted tracks from clipping or shifting their stereo image.
    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard supported, frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        for buffer in buffers {
            guard buffer.mData != nil, buffer.mNumberChannels > 0,
                  Int(buffer.mDataByteSize) / MemoryLayout<Float>.size >= frames * Int(buffer.mNumberChannels) else { return }
        }
        for frame in 0..<frames {
            var peak: Float = 0
            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                for channel in 0..<channels {
                    let sample = samples[frame * channels + channel]
                    if sample.isFinite { peak = max(peak, abs(sample) * gain) }
                }
            }
            let required: Float = peak > 0.98 ? 0.98 / peak : 1
            limiter = min(required, 1 - (1 - limiter) * release)
            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                for channel in 0..<channels {
                    let index = frame * channels + channel
                    let value = samples[index] * gain * limiter
                    samples[index] = value.isFinite ? max(-0.98, min(0.98, value)) : 0
                }
            }
        }
    }
}

final class NormalizationTap {
    let mix: AVAudioMix
    init(track: AVAssetTrack, decibels: Double, onPrepared: @escaping (Bool) -> Void) throws {
        let state = Unmanaged.passRetained(NormalizationDSP(decibels: decibels, onPrepared: onPrepared))
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: state.toOpaque(), init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<NormalizationDSP>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<NormalizationDSP>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
            }, unprepare: nil, process: { tap, count, _, buffers, actualCount, flags in
                let status = MTAudioProcessingTapGetSourceAudio(tap, count, buffers, flags, nil, actualCount)
                guard status == noErr else { actualCount.pointee = 0; return }
                Unmanaged<NormalizationDSP>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    .process(buffers, frames: actualCount.pointee)
            })
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            state.release()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        self.mix = mix
    }
}
