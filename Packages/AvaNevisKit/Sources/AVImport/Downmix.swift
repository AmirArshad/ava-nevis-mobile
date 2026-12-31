import AudioToolbox

/// How the channels of a track become one.
///
/// Not left to the system's converter, which may keep only the first channel: see
/// `PCMConverter` in AVCapture.
enum Downmix {
    /// The weight of each channel. They add up to 1, so the mix can never clip, and the same
    /// sound on the left and on the right keeps its level.
    ///
    /// Speech in a film is in the centre alone. An even mix of 5.1 sound would lower it by
    /// 16 dB; here it loses 6 dB, and front left and right together 8 dB. The channel for
    /// low frequencies has no speech.
    static func weights(channels: Int, layout: UnsafePointer<AudioChannelLayout>?) -> [Float] {
        let even = [Float](repeating: 1 / Float(max(1, channels)), count: channels)
        guard channels > 2, let labels = layout.flatMap(labels), labels.count == channels,
              !labels.contains(kAudioChannelLabel_Unknown), !labels.contains(where: { $0 >> 16 != 0 })
        else { return even }
        let parts = labels.map { label -> Float in
            switch label {
            case kAudioChannelLabel_Center, kAudioChannelLabel_Mono: 5
            case kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_LeftTotal, kAudioChannelLabel_RightTotal: 2
            case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2: 0
            default: 0.5
            }
        }
        let sum = parts.reduce(0, +)
        return sum > 0 ? parts.map { $0 / sum } : even
    }

    /// Adds the mix of interleaved frames to `target`.
    static func mix(_ source: UnsafeBufferPointer<Float>, weights: [Float], into target: inout [Int16]) {
        let channels = weights.count
        weights.withUnsafeBufferPointer { weights in
            for frame in 0..<source.count / channels {
                var sum: Float = 0
                for channel in 0..<channels { sum += source[frame * channels + channel] * weights[channel] }
                let value = (sum * 32_768).rounded()
                target.append(value.isNaN ? 0 : Int16(max(-32_768, min(32_767, value))))
            }
        }
    }

    /// The even mix of interleaved frames, for what the app's own decoder gives.
    static func evenMix(_ samples: [Int16], channels: Int) -> [Int16] {
        let frames = samples.count / channels
        return [Int16](unsafeUninitializedCapacity: frames) { mixed, count in
            samples.withUnsafeBufferPointer { samples in
                for frame in 0..<frames {
                    var sum = 0
                    for channel in 0..<channels { sum += Int(samples[frame * channels + channel]) }
                    mixed[frame] = Int16(sum / channels)
                }
            }
            count = frames
        }
    }

    private static func labels(_ layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel]? {
        switch layout.pointee.mChannelLayoutTag {
        case kAudioChannelLayoutTag_UseChannelDescriptions:
            return described(layout)
        case kAudioChannelLayoutTag_UseChannelBitmap:
            return labels(kAudioFormatProperty_ChannelLayoutForBitmap, layout.pointee.mChannelBitmap.rawValue)
        case let tag:
            return labels(kAudioFormatProperty_ChannelLayoutForTag, tag)
        }
    }

    /// The list at the end of the struct, which Swift sees with one element only.
    private static func described(_ layout: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
        let list = UnsafeRawPointer(layout).advanced(by: MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!)
            .assumingMemoryBound(to: AudioChannelDescription.self)
        return UnsafeBufferPointer(start: list, count: Int(layout.pointee.mNumberChannelDescriptions)).map(\.mChannelLabel)
    }

    /// Asks the system which channels a tag or a bitmap stands for.
    private static func labels(_ property: AudioFormatPropertyID, _ value: UInt32) -> [AudioChannelLabel]? {
        var value = value
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(property, 4, &value, &size) == noErr, size >= MemoryLayout<AudioChannelLayout>.size else { return nil }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { bytes.deallocate() }
        guard AudioFormatGetProperty(property, 4, &value, &size, bytes) == noErr else { return nil }
        // The answer keeps the tag it was asked for, with the list filled in.
        return described(bytes.assumingMemoryBound(to: AudioChannelLayout.self))
    }
}
