import Accelerate
import AudioToolbox

// UnsafeMutableAudioBufferListPointer comes from this overlay on iOS; macOS finds it without.
import AVFoundation

/// Apple's AUiPodTimeOther (`ipto`), the unit Pocket Casts uses, rendered on the caller's thread.
/// It works in blocks of 11.6 ms (512 frames at 44.1 kHz, scaling with the sample rate within a frame),
/// pulling a block's input and keeping the output it has not been asked for, while it reports a latency
/// of 0. A render therefore pulls up to a block of input ahead of the frames it returns, so `render`
/// holds back what the queue cannot cover and `flush` renders the rest against silence.
final class TimePitchUnit: StretchUnit {
    /// A frame or so off the unit's own until its first pull.
    private var block: Int
    private let nominalBlock: Int

    // In blocks, fitted to where speech at 0.75-3x lines up with its source best, then a fifth of a block
    // more so a tone burst's smeared onset and end also land within 300 frames of the media.
    // On the estimated block, which the first pull does not revise, so the lead cut at the start and
    // the tail rendered at the end agree.
    func lag(_ rate: Double) -> Int {
        Int((Double(nominalBlock) * min(2.4, 0.3 + 1.456 / rate)).rounded())
    }

    private let channels: Int
    var rate: Double = 1 {
        didSet { AudioUnitSetParameter(unit, kTimePitchParam_Rate, kAudioUnitScope_Global, 0, AudioUnitParameterValue(rate), 0) }
    }

    private let unit: AudioUnit
    private let output: UnsafeMutableAudioBufferListPointer
    private var input: [Float] = []
    private var inputStart = 0
    private var sampleTime = 0.0

    private static let maximumFrames = 8192

    init(format: PCMFormat) {
        channels = format.channelCount
        block = Int((format.sampleRate * 512 / 44100).rounded())
        nominalBlock = block
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter, componentSubType: kAudioUnitSubType_AUiPodTimeOther,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
        )
        var instance: AudioUnit?
        // A system unit present on every supported OS: failing here means the OS is broken.
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let instance else {
            fatalError("AUiPodTimeOther is unavailable")
        }
        unit = instance
        output = AudioBufferList.allocate(maximumBuffers: channels)
        for channel in 0..<channels {
            output[channel] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0,
                                          mData: UnsafeMutableRawPointer.allocate(byteCount: Self.maximumFrames * 4, alignment: 16))
        }
        var stream = AudioStreamBasicDescription(
            mSampleRate: format.sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0
        )
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &stream, size)
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &stream, size)
        var maximum = UInt32(Self.maximumFrames)
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximum, 4)
        var callback = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, data in
            Unmanaged<TimePitchUnit>.fromOpaque(refCon).takeUnretainedValue().pull(Int(frames), into: data!)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                             &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        AudioUnitInitialize(unit)
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        for buffer in output { buffer.mData?.deallocate() }
        output.unsafeMutablePointer.deallocate()
    }

    private var unpulledFrames: Int { (input.count - inputStart) / channels }

    // One pull per block of output, the first at the block's own size whatever the rate: so the output
    // made but not yet returned is known exactly. `queuedFrames` counts it as input, less what the
    // first pull took beyond a block's share, so the caller's totals stay whole.
    // Above 3x the unit caps a pull at 3 blocks of input and pulls the rest of a block's input
    // separately, so blocks made are counted by input pulled rather than by pull.
    private var primed = false, blocksMade = 0.0, returned = 0
    private var held: Int { primed ? Int(blocksMade.rounded()) * block - returned : 0 }

    var queuedFrames: Int {
        !primed ? unpulledFrames : unpulledFrames + block + Int((Double(held - block) * rate).rounded())
    }

    func append(_ samples: [Float]) {
        // Drop the consumed head only once it is the bigger half, so each sample moves O(1) times.
        if inputStart == input.count {
            input.removeAll(keepingCapacity: true)
            inputStart = 0
        } else if inputStart > input.count / 2 {
            input.removeFirst(inputStart)
            inputStart = 0
        }
        input += samples
    }

    func render(_ frames: Int) -> [Float] {
        // A block ahead at this rate, the first pull a block at 1x, and a frame of rounding each.
        let reserve = Int((Double(block + 1) * (rate + 1)).rounded(.up))
        return flush(min(frames, held + max(Int(Double(unpulledFrames - reserve) / rate), 0)))
    }

    func flush(_ frames: Int) -> [Float] {
        returned += frames
        return [Float](unsafeUninitializedCapacity: frames * channels) { buffer, count in
            var done = 0
            while done < frames {
                let slice = min(frames - done, Self.maximumFrames)
                renderSlice(slice, into: buffer.baseAddress! + done * channels)
                done += slice
            }
            count = frames * channels
        }
    }

    private func renderSlice(_ frames: Int, into target: UnsafeMutablePointer<Float>) {
        for channel in 0..<channels { output[channel].mDataByteSize = UInt32(frames * 4) }
        var flags = AudioUnitRenderActionFlags()
        var time = AudioTimeStamp()
        time.mSampleTime = sampleTime
        time.mFlags = .sampleTimeValid
        sampleTime += Double(frames)
        AudioUnitRender(unit, &flags, &time, 0, UInt32(frames), output.unsafeMutablePointer)
        for channel in 0..<channels {
            cblas_scopy(Int32(frames), output[channel].mData!.assumingMemoryBound(to: Float.self), 1,
                        target + channel, Int32(channels))
        }
    }

    private func pull(_ frames: Int, into data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        if primed {
            blocksMade += Double(frames) / (Double(block) * rate)
        } else {
            block = frames
            blocksMade = 1
            primed = true
        }
        let available = min(frames, unpulledFrames)
        input.withUnsafeBufferPointer { samples in
            for channel in 0..<channels {
                let target = buffers[channel].mData!.assumingMemoryBound(to: Float.self)
                if available > 0 {
                    cblas_scopy(Int32(available), samples.baseAddress! + inputStart + channel, Int32(channels), target, 1)
                }
                (target + available).update(repeating: 0, count: frames - available)
            }
        }
        inputStart += available * channels
        return noErr
    }
}
