@testable import PlaybackRender
import XCTest

/// Speed through `TimeStretch` as the feeder drives it: 4410-frame chunks of one second at 44.1 kHz.
final class TimeStretchTests: XCTestCase {
    private let mono = PCMFormat(sampleRate: 44100, channelCount: 1)
    private let tone = TimeStretchTests.sine([440])

    private static func sine(_ frequencies: [Float], frames: Int = 44100) -> [Float] {
        (0..<frames).map { frame in
            frequencies.reduce(0) { $0 + 0.25 * sinf(Float(frame) * 2 * .pi * $1 / 44100) }
        }
    }

    private func chunks(_ samples: [Float], format: PCMFormat, from start: Int64 = 0) -> [TaggedChunk] {
        let block = 4410 * format.channelCount
        return stride(from: 0, to: samples.count, by: block).map { offset in
            let slice = Array(samples[offset..<min(offset + block, samples.count)])
            let tag = SegmentTag(item: 1, mediaStartFrame: start + Int64(offset / format.channelCount),
                                 frameCount: Int64(slice.count / format.channelCount))
            return TaggedChunk(samples: slice, format: format, tags: [tag])
        }
    }

    private func run(_ samples: [Float], rate: Double, format: PCMFormat? = nil) -> [TimeStretch.Chunk] {
        var stretch = TimeStretch()
        let format = format ?? mono
        return chunks(samples, format: format).flatMap { stretch.process($0, rate: rate) } + stretch.finish()
    }

    /// Upward zero crossings a second in the middle of `samples`, away from the edges.
    private func frequency(_ samples: [Float]) -> Double {
        let middle = samples[(samples.count / 10)..<(samples.count * 9 / 10)]
        let crossings = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        return Double(crossings) / (Double(middle.count) / 44100)
    }

    func testEachRateShortensOrLengthensByTheRateAndKeepsThePitch() {
        for (rate, expected) in [(0.8, 55125.0), (1.5, 29400), (2, 22050), (3, 14700)] {
            let output = run(tone, rate: rate).flatMap(\.samples)
            XCTAssertEqual(Double(output.count), expected, accuracy: 2, "rate \(rate)")
            XCTAssertEqual(frequency(output), 440, accuracy: 5, "rate \(rate)")
        }
    }

    func testEveryRateFromAQuarterToFourTimesStreamsExactAndContinuous() {
        let constant = [Float](repeating: 0.5, count: 441_000)
        for rate in [0.25, 0.5, 0.75, 1.5, 2, 3, 3.5, 4] {
            var stretch = TimeStretch()
            let streamed = chunks(constant, format: mono).flatMap { stretch.process($0, rate: rate) }.flatMap(\.samples)
            let all = streamed + stretch.finish().flatMap(\.samples)
            XCTAssertEqual(Double(all.count), 441_000 / rate, accuracy: 2, "rate \(rate)")
            XCTAssertGreaterThan(Double(streamed.count), 441_000 / rate * 0.8, "streamed before finish, rate \(rate)")
            XCTAssertGreaterThan(all.dropFirst(6000).dropLast(6000).min() ?? 0, 0.4, "rate \(rate)")
        }
    }

    /// A tone of exactly 64 samples a period under a linear envelope: a dropped or repeated 512-frame
    /// block steps the envelope the stretched output follows, which a straight line has no sign of.
    func testNoBlockIsDroppedOrRepeatedAtAnyRateRateOrChannelCount() {
        for (sampleRate, channels) in [(44100.0, 1), (48000, 1), (44100, 2), (48000, 2)] {
            let format = PCMFormat(sampleRate: sampleRate, channelCount: channels)
            let frames = 132_300
            let samples = (0..<frames * channels).map { index -> Float in
                let frame = index / channels
                return (0.1 + 0.8 * Float(frame) / Float(frames)) * sinf(Float(frame % 64) * 2 * .pi / 64)
            }
            for rate in [0.5, 0.75, 1.5, 2, 3, 4] {
                var stretch = TimeStretch()
                let output = chunks(samples, format: format).flatMap { stretch.process($0, rate: rate) }.flatMap(\.samples)
                    + stretch.finish().flatMap(\.samples)
                let levels = stride(from: 6144, to: output.count / channels - 6144 - 512, by: 512).map { start -> Float in
                    let power = (start..<start + 512).reduce(Float(0)) { $0 + output[$1 * channels] * output[$1 * channels] } / 512
                    return (2 * power).squareRoot()
                }
                let bend = zip(zip(levels, levels.dropFirst()), levels.dropFirst(2)).map { abs($0.0 - 2 * $0.1 + $1) }.max() ?? 1
                XCTAssertLessThan(bend, 0.0004, "\(sampleRate) Hz x\(channels), rate \(rate)")
            }
        }
    }

    func testTheLengthIsExactToAFewFramesAtEverySampleRate() {
        for sampleRate in [8000.0, 22050, 44100, 48000, 96000] {
            let format = PCMFormat(sampleRate: sampleRate, channelCount: 1)
            let frames = 120_000
            for rate in [0.5, 0.8, 1.5, 2, 3, 4] {
                var stretch = TimeStretch()
                var output = 0
                for start in stride(from: 0, to: frames, by: 1000) {
                    let tag = SegmentTag(item: 1, mediaStartFrame: Int64(start), frameCount: 1000)
                    output += stretch.process(TaggedChunk(samples: [Float](repeating: 0.5, count: 1000), format: format, tags: [tag]), rate: rate)
                        .reduce(0) { $0 + Int($1.frameCount) }
                }
                output += stretch.finish().reduce(0) { $0 + Int($1.frameCount) }
                XCTAssertEqual(Double(output), Double(frames) / rate, accuracy: 2, "\(sampleRate) Hz, rate \(rate)")
            }
        }
    }

    /// Streams 4410-frame chunks of a constant, ten per segment, at each segment's rate; `empty` sends a
    /// zero-frame chunk at the rate first, as the feeder does when the rate changes between chunks.
    private func streamAcrossRateChanges(_ segments: [(rate: Double, empty: Bool)]) -> (output: [Float], spans: [TimeStretch.Span], expected: Double) {
        var stretch = TimeStretch()
        var chunks: [TimeStretch.Chunk] = []
        var start: Int64 = 0, expected = 0.0
        for (rate, empty) in segments {
            if empty {
                chunks += stretch.process(TaggedChunk(samples: [], format: mono, tags: [SegmentTag(item: 1, mediaStartFrame: start, frameCount: 0)]), rate: rate)
            }
            for _ in 0..<10 {
                let tag = SegmentTag(item: 1, mediaStartFrame: start, frameCount: 4410)
                chunks += stretch.process(TaggedChunk(samples: [Float](repeating: 0.5, count: 4410), format: mono, tags: [tag]), rate: rate)
                start += 4410
                expected += 4410 / rate
            }
        }
        chunks += stretch.finish()
        return (chunks.flatMap(\.samples), chunks.flatMap(\.spans), expected)
    }

    func testARateChangeKeepsTheTotalTheMediaAndTheLevel() {
        let scenarios: [[(rate: Double, empty: Bool)]] = [
            [(1.5, false), (3, false)], [(3, false), (1.5, false)], [(4, false), (0.25, false)],
            [(1.5, false), (1, true), (1.5, false)], [(1.5, false), (1, false), (1.5, false)],
        ]
        for (index, segments) in scenarios.enumerated() {
            let (output, spans, expected) = streamAcrossRateChanges(segments)
            XCTAssertEqual(Double(output.count), expected, accuracy: 8, "scenario \(index)")
            // Each span carries on from the media the one before ended at, so the position never jumps.
            var next: Int64 = 0
            for span in spans where span.tag.frameCount > 0 {
                XCTAssertEqual(span.tag.mediaStartFrame, next, "scenario \(index)")
                next = span.tag.mediaStartFrame + span.tag.frameCount
            }
            XCTAssertEqual(next, Int64(44100 * segments.count), "scenario \(index)")
            let low = output.indices.filter { $0 > 6000 && $0 < output.count - 6000 && output[$0] < 0.4 }
            // The new unit fades in as after a seek: up to a block (measured 222-471 frames), nothing longer.
            XCTAssertLessThanOrEqual(low.count, 512, "scenario \(index)")
            XCTAssertLessThanOrEqual((low.last ?? 0) - (low.first ?? 0), 512, "scenario \(index)")
        }
    }

    /// The unit lags by about 93 ms at 1x and reports none; uncut, a tone heard from 0.5 s at 1.5x
    /// would start 80 ms late and its last 80 ms would never come out.
    func testTheOutputLinesUpWithTheMedia() {
        let burst = tone.indices.map { $0 >= 11025 && $0 < 33075 ? tone[$0] : 0 } + [Float](repeating: 0, count: 11025)
        for (rate, start, end) in [(0.5, 22050, 66150), (0.75, 14700, 44100), (1.25, 8820, 26460), (1.5, 7350, 22050), (3, 3675, 11025)] {
            let output = run(burst, rate: rate).flatMap(\.samples)
            let loud = output.indices.filter { abs(output[$0]) > 0.125 }
            XCTAssertEqual(Double(loud.first!), Double(start), accuracy: 300, "rate \(rate)")
            // The unit's window spreads a burst's end over about a window of output, twice as long at 0.5x.
            XCTAssertEqual(Double(loud.last!), Double(end), accuracy: 300 / min(rate, 1), "rate \(rate)")
        }
    }

    /// A chord's common period (55 Hz here) is below what a pitch-period stretch can find, which smeared
    /// it into noise with Sonic. The spectral unit modulates the notes' amplitudes instead (a pure-sine
    /// SNR near 1 dB), so this checks that the energy stays at the notes, not that each is a clean sine.
    func testAChordKeepsItsEnergyAtItsNotesAtThreeTimes() {
        let notes: [Float] = [220, 275, 330]
        let output = run(Self.sine(notes, frames: 132_300), rate: 3).flatMap(\.samples)
        let middle = Array(output[11025..<33075])
        func power(at frequency: Float) -> Float {
            let omega = 2 * Float.pi * frequency / 44100
            var sine: Float = 0, cosine: Float = 0
            for (index, sample) in middle.enumerated() {
                sine += sample * sinf(omega * Float(index))
                cosine += sample * cosf(omega * Float(index))
            }
            return sine * sine + cosine * cosine
        }
        let total = (100...500).reduce(Float(0)) { $0 + power(at: Float($1)) }
        let atNotes = (100...500).filter { hertz in notes.contains { abs(Float(hertz) - $0) <= $0 * 0.04 } }
            .reduce(Float(0)) { $0 + power(at: Float($1)) }
        // Measured 0.77 with ipto; spread evenly over 100-500 Hz the notes' bands would hold about 0.17.
        XCTAssertGreaterThan(atNotes / total, 0.6)
    }

    func testTheSpansCoverEveryMediaFrameOnceAndSumToTheOutput() {
        let output = run(tone, rate: 1.5)
        let spans = output.flatMap(\.spans)
        XCTAssertEqual(spans.reduce(0) { $0 + $1.outputFrames }, output.reduce(0) { $0 + $1.frameCount })
        XCTAssertEqual(spans.reduce(0) { $0 + $1.tag.frameCount }, 44100)
        for (span, next) in zip(spans, spans.dropFirst()) {
            XCTAssertEqual(next.tag.mediaStartFrame, span.tag.mediaStartFrame + span.tag.frameCount)
        }
    }

    func testStereoChannelsStayInStep() {
        let stereo = tone.flatMap { [$0, -$0] }
        let output = run(stereo, rate: 1.5, format: PCMFormat(sampleRate: 44100, channelCount: 2)).flatMap(\.samples)
        XCTAssertEqual(Double(output.count / 2), 29400, accuracy: 147)
        let error = stride(from: 0, to: output.count, by: 2).map { abs(output[$0] + output[$0 + 1]) }.max()!
        XCTAssertLessThan(error, 0.001)
    }

    func testAtRateOneChunksPassThroughUntouched() {
        var stretch = TimeStretch()
        let chunk = chunks(tone, format: mono)[3]
        let output = stretch.process(chunk, rate: 1)
        XCTAssertEqual(output.map(\.samples), [chunk.samples])
        XCTAssertEqual(output.flatMap(\.spans), [TimeStretch.Span(tag: chunk.tags[0], format: mono, outputFrames: 4410)])
    }

    func testReturningToRateOneFlushesTheStretchThenPassesThrough() {
        var stretch = TimeStretch()
        let input = chunks(tone, format: mono)
        let fast = stretch.process(input[0], rate: 1.5)
        let output = stretch.process(input[1], rate: 1)
        XCTAssertEqual(output.last?.samples, input[1].samples)
        let stretched = (fast + output.dropLast()).flatMap(\.spans)
        XCTAssertEqual(stretched.reduce(0) { $0 + $1.tag.frameCount }, 4410)
        XCTAssertEqual(Double(stretched.reduce(0) { $0 + $1.outputFrames }), 2940, accuracy: 1)
        XCTAssertEqual(stretch.finish().count, 0)
    }

    private func stretchedAtRate(_ samples: [Float], sampleRate: Int, rate: Double) -> [Float] {
        let format = PCMFormat(sampleRate: Double(sampleRate), channelCount: 1)
        var stretch = TimeStretch()
        let block = sampleRate / 10
        var chunks: [TimeStretch.Chunk] = []
        for start in stride(from: 0, to: samples.count, by: block) {
            let slice = Array(samples[start..<min(start + block, samples.count)])
            let tag = SegmentTag(item: 1, mediaStartFrame: Int64(start), frameCount: Int64(slice.count))
            chunks += stretch.process(TaggedChunk(samples: slice, format: format, tags: [tag]), rate: rate)
        }
        return (chunks + stretch.finish()).flatMap(\.samples)
    }

    /// AUNewTimePitch's lag scales with the sample rate, so the cut at the start and the render at the
    /// end must too: the burst lands at its media time and the tone starts at frame 0 and runs to the end.
    func testTheOutputLinesUpWithTheMediaAtEverySampleRate() {
        for sampleRate in [8000, 11025, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000, 176_400, 192_000] {
            let perMillisecond = Double(sampleRate) / 1000
            let centre = sampleRate
            let half = Int(0.005 * Double(sampleRate))
            let burst = (0..<(2 * sampleRate)).map { frame -> Float in
                let offset = frame - centre
                guard abs(offset) < half else { return 0 }
                let hann = 0.5 + 0.5 * cosf(.pi * Float(offset) / Float(half))
                return hann * sinf(2 * .pi * 1000 * Float(offset) / Float(sampleRate))
            }
            let tone = (0..<(2 * sampleRate)).map { 0.25 * sinf(2 * .pi * 440 * Float($0) / Float(sampleRate)) }
            for rate in [1.5, 2] {
                let label = "\(sampleRate) Hz at \(rate)x"
                let output = stretchedAtRate(burst, sampleRate: sampleRate, rate: rate)
                let peak = output.indices.max { abs(output[$0]) < abs(output[$1]) }!
                XCTAssertEqual(Double(peak) / perMillisecond, Double(centre) / rate / perMillisecond, accuracy: 12, "burst \(label)")

                let heard = stretchedAtRate(tone, sampleRate: sampleRate, rate: rate)
                let loud = heard.indices.filter { abs(heard[$0]) > 0.05 }
                XCTAssertLessThan(Double(loud.first!) / perMillisecond, 10, "tone start \(label)")
                XCTAssertLessThan(Double(heard.count - 1 - loud.last!) / perMillisecond, 10, "tone tail \(label)")
            }
        }
    }

    // A replay after an auto-flush starts mid-chunk: frames before the cut were heard.
    func testDroppingTheFirstFramesKeepsTheMediaFramesTheRestCarries() {
        let format = PCMFormat(sampleRate: 4, channelCount: 1)
        let fast = TimeStretch.Span(tag: SegmentTag(item: 1, mediaStartFrame: 0, frameCount: 4), format: format, outputFrames: 2)
        let join = TimeStretch.Span(tag: SegmentTag(item: 2, mediaStartFrame: 0, frameCount: 0), format: format, outputFrames: 0)
        let next = TimeStretch.Span(tag: SegmentTag(item: 2, mediaStartFrame: 0, frameCount: 4), format: format, outputFrames: 4)
        let chunk = TimeStretch.Chunk(samples: [0, 1, 2, 3, 4, 5], format: format, spans: [fast, join, next])

        let atJoin = chunk.dropping(first: 2)
        XCTAssertEqual(atJoin.samples, [2, 3, 4, 5])
        XCTAssertEqual(atJoin.spans, [join, next])

        let inNext = chunk.dropping(first: 3)
        XCTAssertEqual(inNext.samples, [3, 4, 5])
        XCTAssertEqual(inNext.spans, [
            TimeStretch.Span(tag: SegmentTag(item: 2, mediaStartFrame: 1, frameCount: 3), format: format, outputFrames: 3),
        ])
    }
}
