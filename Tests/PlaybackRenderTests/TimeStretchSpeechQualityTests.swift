import AudioToolbox
import AVFoundation
import PlaybackDecode
@testable import PlaybackRender
import XCTest

/// Speech through `TimeStretch` at podcast speeds, scored by STOI against the source through the ideal
/// time map, by its spectrum's distance from the source's, and counted for samples over the -1 dBFS
/// ceiling the app's limiter leaves before the stretch. `STRETCH_QUALITY=1` prints the comparison
/// table (the unit, ffmpeg `atempo`, Rubber Band) the choice of unit rests on (ADR-0030).
final class TimeStretchSpeechQualityTests: XCTestCase {
    /// 10 s of a public-domain LibriVox reading (The Art of War, chapter 1), 96 kbps mono MP3.
    private static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Speech/speech.mp3")
    private static let ceiling = Float(pow(10, -1.0 / 20))
    static let sampleRate = 44100.0
    private static let rates = [1.25, 1.5, 2]

    /// The fixture scaled so its peak sits at the ceiling, as a limiter before the stretch leaves it.
    static func speech() throws -> [Float] {
        try XCTSkipUnless(FFmpegStreamDecoder.isAvailable)
        let decoder = FFmpegStreamDecoder(reader: try FileByteReader(url: fixture))
        _ = try decoder.open()
        var samples: [Float] = []
        while let chunk = decoder.nextChunk() {
            samples += chunk
        }
        let peak = samples.map(abs).max()!
        return samples.map { $0 * ceiling / peak }
    }

    /// Through `TimeStretch` and its limiter in tenth-of-a-second chunks, as the feeder drives it.
    static func stretched(_ samples: [Float], rate: Double) -> [Float] {
        let format = PCMFormat(sampleRate: sampleRate, channelCount: 1)
        var stretch = TimeStretch()
        var output: [Float] = []
        for start in stride(from: 0, to: samples.count, by: 4410) {
            let slice = Array(samples[start..<min(start + 4410, samples.count)])
            let tag = SegmentTag(item: 1, mediaStartFrame: Int64(start), frameCount: Int64(slice.count))
            output += stretch.process(TaggedChunk(samples: slice, format: format, tags: [tag]), rate: rate).flatMap(\.samples)
        }
        return output + stretch.finish().flatMap(\.samples)
    }

    private static func overCeiling(_ samples: [Float]) -> Int {
        samples.count { abs($0) > ceiling }
    }

    /// Rubber Band R3 scores .932/.902/.847 at 1.25/1.5/2x.
    func testSpeechKeepsItsEnvelopesAtEveryPodcastSpeed() throws {
        let source = try Self.speech()
        let source10k = SpeechIntelligibility.resample(source, from: Self.sampleRate)
        for rate in Self.rates {
            let output = Self.stretched(source, rate: rate)
            let score = SpeechIntelligibility.score(reference: source10k, processed: SpeechIntelligibility.resample(output, from: Self.sampleRate), rate: rate)
            XCTAssertGreaterThan(score, 0.85, "rate \(rate)")
        }
    }

    /// Mean dB distance of the log spectrum from the source's, level removed. Measured on this fixture:
    /// AUNewTimePitch 3.09/3.77 at 1.5/2x, ipto 2.52/2.73; the limits sit between, nearer ipto.
    func testStretchedSpeechKeepsTheSourcesSpectrum() throws {
        let source = try Self.speech()
        for (rate, limit) in [(1.5, 2.8), (2.0, 3.2)] {
            let output = Self.stretched(source, rate: rate)
            let distance = SpectralColoration.distance(source: source, output: output, rate: rate, sampleRate: Self.sampleRate)
            XCTAssertLessThan(distance, limit, "rate \(rate)")
        }
    }

    /// Measured: AUNewTimePitch lost 1.3/1.8 dB at 1.5/2x, ipto gains under 0.2.
    func testStretchedSpeechKeepsItsLevel() throws {
        let source = try Self.speech()
        func rms(_ samples: [Float]) -> Double { sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count)) }
        for rate in [1.5, 2.0] {
            let output = Self.stretched(source, rate: rate)
            let change = 20 * log10(rms(output) / rms(Array(source.prefix(Int(Double(output.count) * rate)))))
            XCTAssertEqual(change, 0, accuracy: 0.5, "rate \(rate)")
        }
    }

    /// Speech driven 12 dB into the ceiling, as loud programme leaves a limiter: the stretch's overlaps
    /// rebuild peaks over it.
    func testStretchedLoudSpeechStaysUnderTheCeiling() throws {
        let loud = try Self.speech().map { min(max($0 * 4, -Self.ceiling), Self.ceiling) }
        for rate in [0.75] + Self.rates + [3] {
            let output = Self.stretched(loud, rate: rate)
            XCTAssertEqual(Self.overCeiling(output), 0, "rate \(rate)")
        }
    }

    func testQualityReport() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STRETCH_QUALITY"] == "1", "set STRETCH_QUALITY=1 to print the table")
        let source = try Self.speech()
        let source10k = SpeechIntelligibility.resample(source, from: Self.sampleRate)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stretch-quality-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("speech.wav")
        try Self.write(source, to: input)

        var lines = ["| stretch | rate | STOI vs source | STOI vs Rubber Band | over -1 dBFS | peak dBFS | length |", "|---|---|---|---|---|---|---|"]
        for rate in Self.rates {
            let rubberband = try Self.external("rubberband", ["-q", "-3", "-T", "\(rate)", input.path, "%@"], in: directory)
            let atempo = try Self.external("ffmpeg", ["-y", "-loglevel", "error", "-i", input.path, "-af", "atempo=\(rate)", "%@"], in: directory)
            let rubberband10k = rubberband.map { SpeechIntelligibility.resample($0, from: Self.sampleRate) }
            var rows: [(String, [Float])] = [("ipto", Self.stretched(source, rate: rate))]
            if let rubberband { rows.append(("Rubber Band R3", rubberband)) }
            if let atempo { rows.append(("ffmpeg atempo", atempo)) }
            for (name, output) in rows {
                let output10k = SpeechIntelligibility.resample(output, from: Self.sampleRate)
                let againstSource = SpeechIntelligibility.score(reference: source10k, processed: output10k, rate: rate)
                let againstRubberband = rubberband10k.map { SpeechIntelligibility.score(reference: $0, processed: output10k) }
                let peak = 20 * log10(Double(output.map(abs).max() ?? 0))
                lines.append(String(format: "| %@ | %.2f | %.4f | %@ | %d | %.2f | %.4f |", name, rate, againstSource,
                                    againstRubberband.map { String(format: "%.4f", $0) } ?? "-",
                                    Self.overCeiling(output), peak, Double(output.count) * rate / Double(source.count)))
            }
        }
        print(lines.joined(separator: "\n"))
    }

    private static func write(_ samples: [Float], to url: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    /// Runs a host tool with "%@" standing for its output WAV, nil when the tool is not installed.
    private static func external(_ tool: String, _ arguments: [String], in directory: URL) throws -> [Float]? {
        #if !os(macOS)
        // The test target also builds for the iOS simulator, which has no Process.
        return nil
        #else
        let output = directory.appendingPathComponent("\(tool)-\(UUID().uuidString).wav")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments.map { $0 == "%@" ? output.path : $0 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "")
        process.environment = environment
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let file = try AVAudioFile(forReading: output, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        #endif
    }
}
