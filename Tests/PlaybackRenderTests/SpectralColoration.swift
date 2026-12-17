import Accelerate

/// A coloration proxy for a stretch of speech: how far each output frame's log spectrum, level removed,
/// lies from the source frame the ideal time map names, in dB averaged over bands and frames. Phasiness
/// and smearing move energy between bands and frames, which STOI's 384 ms envelopes do not see.
enum SpectralColoration {
    private static let frame = 1024, hop = 512, bandCount = 48

    static func distance(source: [Float], output: [Float], rate: Double, sampleRate: Double) -> Double {
        let ranges = bands(sampleRate: sampleRate)
        let dft = try! vDSP.DiscreteFourierTransform(count: frame, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        let window = (0..<frame).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0 + 1) / Double(frame + 1))) }
        let zeros = [Float](repeating: 0, count: frame)
        func spectrum(_ samples: [Float], at start: Int) -> [Float]? {
            guard start >= 0, start + frame <= samples.count else { return nil }
            let (real, imaginary) = dft.transform(real: vDSP.multiply(Array(samples[start..<start + frame]), window), imaginary: zeros)
            let power = vDSP.add(vDSP.square(real), vDSP.square(imaginary))
            let db = ranges.map { 10 * log10(vDSP.mean(power[$0]) + 1e-12) }
            let level = vDSP.mean(db)
            return db.map { $0 - level }
        }
        var total = 0.0, count = 0
        // Frames within 40 dB of the loudest source frame: the rest is noise floor either way.
        var peak = -Float.infinity
        for start in stride(from: 0, to: source.count - frame, by: hop) {
            let level = 10 * log10(vDSP.sumOfSquares(Array(source[start..<start + frame])) + 1e-12)
            peak = max(peak, level)
        }
        for start in stride(from: 0, to: output.count - frame, by: hop) {
            let sourceStart = Int((Double(start) * rate).rounded())
            guard let reference = spectrum(source, at: sourceStart), let processed = spectrum(output, at: start) else { continue }
            let level = 10 * log10(vDSP.sumOfSquares(Array(source[sourceStart..<sourceStart + frame])) + 1e-12)
            guard level > peak - 40 else { continue }
            total += Double(vDSP.mean(vDSP.absolute(vDSP.subtract(processed, reference))))
            count += 1
        }
        return count == 0 ? .infinity : total / Double(count)
    }

    private static func bands(sampleRate: Double) -> [Range<Int>] {
        let binWidth = sampleRate / Double(frame)
        let edges = (0...bandCount).map { 100 * pow(8000.0 / 100, Double($0) / Double(bandCount)) }
        return (0..<bandCount).map { band in
            let low = Int((edges[band] / binWidth).rounded()), high = Int((edges[band + 1] / binWidth).rounded())
            return low..<max(high, low + 1)
        }
    }
}
