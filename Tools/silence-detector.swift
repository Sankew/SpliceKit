#!/usr/bin/env swift
//
//  silence-detector.swift — Finds silent time ranges in audio/video files.
//
//  Uses AVAssetReader + vDSP (Accelerate) for all-native audio analysis.
//  Two modes:
//    - Fixed threshold: silence = RMS below a given dB level
//    - Adaptive (default): classifies speech vs silence using sliding-window
//      energy variance, so it works across different recording levels.
//
//  Used by the Command Palette's silence analysis.
//
//  Usage: silence-detector <file> [--threshold auto] [--min-duration 0.5] [--padding 0.08]
//  Output: JSON with silent time ranges to stdout
//

import AVFoundation
import Accelerate
import Foundation

// MARK: - Types

struct SilentRange: Codable {
    let start: Double
    let end: Double
    let duration: Double
}

struct AnalysisResult: Codable {
    let filePath: String
    let audioTrackCount: Int
    let totalDuration: Double
    let silentRanges: [SilentRange]
    let analysisRange: AnalysisRange?
    let settings: Settings

    struct AnalysisRange: Codable {
        let start: Double
        let end: Double
    }
    struct Settings: Codable {
        let thresholdDB: Double
        let computedThresholdDB: Double?
        let noiseFloorDB: Double?
        let speechLevelDB: Double?
        let minSilenceDuration: Double
        let padding: Double
        let chunkSizeMs: Double
    }
}

// MARK: - High-pass filter
// Removes low-frequency room tone / HVAC rumble that would throw off silence detection.

/// 2nd-order Butterworth high-pass filter coefficients (Q = 0.7071 for flat passband).
func highPassCoefficients(cutoff: Double, sampleRate: Double) -> [Double] {
    let w0 = 2.0 * Double.pi * cutoff / sampleRate
    let alpha = sin(w0) / (2.0 * 0.7071) // Q = 0.7071 for Butterworth
    let cosW0 = cos(w0)
    let a0 = 1.0 + alpha
    // biquad coefficients: b0, b1, b2, a1, a2 (normalized by a0)
    let b0 = ((1.0 + cosW0) / 2.0) / a0
    let b1 = (-(1.0 + cosW0)) / a0
    let b2 = ((1.0 + cosW0) / 2.0) / a0
    let a1 = (-2.0 * cosW0) / a0
    let a2 = (1.0 - alpha) / a0
    return [b0, b1, b2, a1, a2]
}

/// Apply high-pass filter in-place using a manual biquad (Direct Form I).
func applyHighPass(samples: UnsafeMutablePointer<Float>, count: Int, cutoff: Double, sampleRate: Double) {
    let c = highPassCoefficients(cutoff: cutoff, sampleRate: sampleRate)
    // Direct Form I: y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] - a1*y[n-1] - a2*y[n-2]
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    let b0 = Float(c[0]), b1 = Float(c[1]), b2 = Float(c[2])
    let a1 = Float(c[3]), a2 = Float(c[4])
    for i in 0..<count {
        let x0 = samples[i]
        let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        samples[i] = y0
        x2 = x1; x1 = x0
        y2 = y1; y1 = y0
    }
}

// MARK: - Read audio RMS values

/// Read audio from a file and compute RMS energy for each chunk (~93ms at 4096/44100).
/// Returns an array of (timestamp, RMS) pairs for the analysis pipeline.
func readRMSValues(
    filePath: String,
    startTime: Double?,
    endTime: Double?,
    chunkSize: Int = 4096
) async -> (rmsValues: [(time: Double, rms: Float)], totalDuration: Double, audioEnd: Double)? {
    let url = URL(fileURLWithPath: filePath)
    let asset = AVURLAsset(url: url)

    guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
          tracks.count == 1, let track = tracks.first else {
        fputs("Error: Analysis requires one audio track in \(filePath)\n", stderr)
        return nil
    }

    guard let totalDuration = try? await asset.load(.duration).seconds, totalDuration.isFinite else {
        fputs("Error: Could not determine audio duration\n", stderr)
        return nil
    }

    let reader: AVAssetReader
    do {
        reader = try AVAssetReader(asset: asset)
    } catch {
        fputs("Error creating AVAssetReader: \(error)\n", stderr)
        return nil
    }

    // Optionally restrict analysis to a subrange of the file
    let start = startTime ?? 0
    let end = min(endTime ?? totalDuration, totalDuration)
    guard start >= 0, end > start else {
        fputs("Error: Invalid analysis time range\n", stderr)
        return nil
    }
    if startTime != nil || endTime != nil {
        reader.timeRange = CMTimeRange(
            start: CMTimeMakeWithSeconds(start, preferredTimescale: 44100),
            end: CMTimeMakeWithSeconds(end, preferredTimescale: 44100)
        )
    }

    // Preserve channels. Opposite-polarity stereo dialogue can cancel in a mono mix.
    let outputSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: 44100
    ]

    let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return nil }
    reader.add(output)

    guard reader.startReading() else {
        fputs("Error starting reader: \(reader.error?.localizedDescription ?? "unknown")\n", stderr)
        return nil
    }

    let sampleRate: Double = 44100.0
    var rmsValues: [(time: Double, rms: Float)] = []
    var totalSamplesProcessed = 0
    var accumulator = [Float]()
    var channels = 0

    func consume(_ frames: Int) {
        let rms = accumulator.withUnsafeBufferPointer { samples -> Float in
            var loudest: Float = 0
            for channel in 0..<channels {
                var rms: Float = 0
                vDSP_rmsqv(samples.baseAddress!.advanced(by: channel), vDSP_Stride(channels), &rms, vDSP_Length(frames))
                loudest = max(loudest, rms)
            }
            return loudest
        }
        rmsValues.append((start + Double(totalSamplesProcessed) / sampleRate, rms))
        accumulator.removeFirst(frames * channels)
        totalSamplesProcessed += frames
    }

    while let sampleBuffer = output.copyNextSampleBuffer() {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              pcm.mChannelsPerFrame > 0, pcm.mSampleRate == sampleRate else { return nil }
        if channels == 0 { channels = Int(pcm.mChannelsPerFrame) }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = length / MemoryLayout<Float>.size
        let expected = start + Double(totalSamplesProcessed + accumulator.count / channels) / sampleRate
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard Int(pcm.mChannelsPerFrame) == channels, floatCount > 0,
              length == CMSampleBufferGetNumSamples(sampleBuffer) * channels * MemoryLayout<Float>.size,
              abs(pts - expected) <= 1.5 / sampleRate else {
            fputs("Error: Discontinuous or unsupported audio timing\n", stderr)
            return nil
        }


        var samples = [Float](repeating: 0, count: floatCount)
        let status = samples.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else {
            fputs("Error: Could not copy audio samples\n", stderr)
            return nil
        }
        guard samples.allSatisfy({ $0.isFinite }) else { return nil }
        accumulator.append(contentsOf: samples)
        while accumulator.count / channels >= chunkSize { consume(chunkSize) }
    }

    guard reader.status == .completed else {
        fputs("Error reading audio: \(reader.error?.localizedDescription ?? "incomplete audio")\n", stderr)
        return nil
    }
    if !accumulator.isEmpty { consume(accumulator.count / channels) }
    let audioEnd = start + Double(totalSamplesProcessed) / sampleRate
    guard abs(audioEnd - end) <= 1.5 / sampleRate else {
        fputs("Error: Audio does not span the requested interval\n", stderr)
        return nil
    }
    return (rmsValues, totalDuration, min(end, audioEnd))
}

// MARK: - Adaptive threshold using energy variance
//
// The key insight: speech has *varying* energy (words, pauses, emphasis),
// while silence/room tone has *constant* energy. We detect this by computing
// the variance of dB values in a sliding window. High variance = speech.

/// Classify each chunk as speech or silence using sliding window energy variance.
func classifySpeechSilence(
    rmsValues: [(time: Double, rms: Float)],
    windowChunks: Int = 8  // ~0.75s window at 4096/44100
) -> (isSpeech: [Bool], noiseFloorDB: Double, speechDB: Double) {
    let count = rmsValues.count
    // A short voiced selection has too little context to estimate a noise
    // floor. Only classify digital silence for removal in that case.
    guard count > windowChunks else { return (rmsValues.map { $0.rms > 0 }, -96, -96) }

    // Convert to dB for perceptually meaningful variance calculation
    let dbValues = rmsValues.map { $0.rms > 0 ? 20.0 * log10(Double($0.rms)) : -96.0 }

    // Compute sliding window variance of dB values
    var variances = [Double](repeating: 0, count: count)
    let half = windowChunks / 2
    for i in 0..<count {
        let lo = max(0, i - half)
        let hi = min(count - 1, i + half)
        let n = hi - lo + 1
        var sum = 0.0, sumSq = 0.0
        for j in lo...hi {
            sum += dbValues[j]
            sumSq += dbValues[j] * dbValues[j]
        }
        let mean = sum / Double(n)
        variances[i] = sumSq / Double(n) - mean * mean
    }

    // Threshold: chunks with variance above median*0.3 have enough fluctuation to be speech.
    // The 0.5 floor prevents false positives in very quiet content.
    let sortedVar = variances.sorted()
    let medianVar = sortedVar[count / 2]
    let varThreshold = max(medianVar * 0.3, 0.5)

    var isSpeech = variances.map { $0 > varThreshold }

    // Smooth: fill small gaps in speech (< 3 chunks ~ 0.28s) to avoid choppy cuts
    for i in 0..<count {
        if !isSpeech[i] {
            let lookback = max(0, i - 3)
            let lookahead = min(count - 1, i + 3)
            let backSpeech = (lookback..<i).contains(where: { isSpeech[$0] })
            let aheadSpeech = i + 1 <= lookahead && (i+1...lookahead).contains(where: { isSpeech[$0] })
            if backSpeech && aheadSpeech { isSpeech[i] = true }
        }
    }

    // Also mark as speech if the absolute level is well above the noise floor
    let sortedDB = dbValues.sorted()
    let noiseFloor = sortedDB[max(0, count / 10)]      // 10th percentile = noise floor
    let speechLevel = sortedDB[min(count - 1, count * 8 / 10)]  // 80th percentile = speech

    // If a chunk is > noise floor + 70% of dynamic range, it's definitely speech
    let highLevelThreshold = noiseFloor + (speechLevel - noiseFloor) * 0.7
    for i in 0..<count {
        if dbValues[i] > highLevelThreshold { isSpeech[i] = true }
    }

    return (isSpeech, noiseFloor, speechLevel)
}

// MARK: - Find silent ranges from RMS values

/// Convert RMS measurements into discrete silent time ranges.
/// Applies minimum duration filtering and padding to avoid cutting into speech.
func findSilentRanges(
    rmsValues: [(time: Double, rms: Float)],
    thresholdLinear: Float,
    minSilenceDuration: Double,
    padding: Double,
    audioEnd: Double
) -> [SilentRange] {
    var silentRanges: [SilentRange] = []
    var currentSilenceStart: Double? = nil

    for (time, rms) in rmsValues {
        if rms <= thresholdLinear {
            if currentSilenceStart == nil {
                currentSilenceStart = time
            }
        } else {
            if let silStart = currentSilenceStart {
                let silDuration = time - silStart
                if silDuration >= minSilenceDuration {
                    // Inset by padding to keep a small buffer of silence around cuts
                    let paddedStart = silStart + padding
                    let paddedEnd = time - padding
                    if paddedEnd > paddedStart {
                        silentRanges.append(SilentRange(
                            start: paddedStart, end: paddedEnd,
                            duration: paddedEnd - paddedStart
                        ))
                    }
                }
                currentSilenceStart = nil
            }
        }
    }

    // Handle trailing silence (file ends during a silent period)
    if let silStart = currentSilenceStart {
        let silDuration = audioEnd - silStart
        if silDuration >= minSilenceDuration {
            let paddedStart = silStart + padding
            let paddedEnd = audioEnd - padding
            if paddedEnd > paddedStart {
                silentRanges.append(SilentRange(
                    start: paddedStart, end: paddedEnd,
                    duration: paddedEnd - paddedStart
                ))
            }
        }
    }

    return silentRanges
}

// MARK: - Main analysis

/// Orchestrates the full analysis pipeline: read audio -> classify -> extract ranges.
func analyzeAudio(
    filePath: String,
    thresholdDB: Double?,  // nil = auto (adaptive mode)
    minSilenceDuration: Double,
    padding: Double,
    startTime: Double?,
    endTime: Double?
) async -> AnalysisResult? {
    guard let (rmsValues, totalDuration, audioEnd) = await readRMSValues(
        filePath: filePath, startTime: startTime, endTime: endTime
    ) else { return nil }

    guard !rmsValues.isEmpty else {
        fputs("Error: No audio data read\n", stderr)
        return nil
    }

    let sampleRate: Double = 44100.0
    let chunkSize = 4096
    let chunkMs = Double(chunkSize) / sampleRate * 1000.0

    var noiseFloorDB: Double? = nil
    var speechDB: Double? = nil
    var computedDB: Double? = nil
    let effectiveDB: Double
    let silentRanges: [SilentRange]

    if let manualDB = thresholdDB {
        // Fixed threshold mode -- user specified an exact dB level
        let thresholdLinear = Float(pow(10.0, manualDB / 20.0))
        effectiveDB = manualDB
        silentRanges = findSilentRanges(
            rmsValues: rmsValues,
            thresholdLinear: thresholdLinear,
            minSilenceDuration: minSilenceDuration,
            padding: padding,
            audioEnd: audioEnd
        )
    } else {
        // Adaptive mode: use energy variance to classify speech vs silence
        let (isSpeech, noise, speech) = classifySpeechSilence(rmsValues: rmsValues)
        noiseFloorDB = noise
        speechDB = speech
        // Place the threshold at 35% of the dynamic range above the noise floor
        effectiveDB = noise + (speech - noise) * 0.35
        computedDB = effectiveDB
        fputs("Adaptive: noise=\(String(format: "%.1f", noise)) dB, speech=\(String(format: "%.1f", speech)) dB\n", stderr)

        // Convert boolean classification to time ranges
        var ranges: [SilentRange] = []
        var silenceStart: Double? = nil
        for i in 0..<rmsValues.count {
            let time = rmsValues[i].time
            if !isSpeech[i] {
                if silenceStart == nil { silenceStart = time }
            } else {
                if let start = silenceStart {
                    let dur = time - start
                    if dur >= minSilenceDuration {
                        let ps = start + padding
                        let pe = time - padding
                        if pe > ps { ranges.append(SilentRange(start: ps, end: pe, duration: pe - ps)) }
                    }
                    silenceStart = nil
                }
            }
        }
        // Trailing silence
        if let start = silenceStart {
            let dur = audioEnd - start
            if dur >= minSilenceDuration {
                let ps = start + padding
                let pe = audioEnd - padding
                if pe > ps { ranges.append(SilentRange(start: ps, end: pe, duration: pe - ps)) }
            }
        }
        silentRanges = ranges
    }

    var analysisRange: AnalysisResult.AnalysisRange? = nil
    if startTime != nil || endTime != nil {
        analysisRange = .init(start: startTime ?? 0, end: audioEnd)
    }

    return AnalysisResult(
        filePath: filePath,
        audioTrackCount: 1,
        totalDuration: totalDuration,
        silentRanges: silentRanges,
        analysisRange: analysisRange,
        settings: .init(
            thresholdDB: effectiveDB,
            computedThresholdDB: computedDB,
            noiseFloorDB: noiseFloorDB,
            speechLevelDB: speechDB,
            minSilenceDuration: minSilenceDuration,
            padding: padding,
            chunkSizeMs: chunkMs
        )
    )
}

// MARK: - Argument Parsing

var filePath: String?
var thresholdDB: Double? = nil  // nil = auto
var minSilenceDuration = 0.5
var padding = 0.08
var startTime: Double?
var endTime: Double?

var i = 1
let cliArgs = CommandLine.arguments
while i < cliArgs.count {
    let arg = cliArgs[i]
    switch arg {
    case "--threshold", "--min-duration", "--padding", "--start", "--end":
        i += 1
        if arg == "--threshold", i < cliArgs.count, cliArgs[i] == "auto" {
            thresholdDB = nil
            break
        }
        guard i < cliArgs.count, let value = Double(cliArgs[i]), value.isFinite,
              arg == "--threshold" || value >= 0 else {
            fputs("Invalid or missing value for \(arg)\n", stderr)
            exit(1)
        }
        switch arg {
        case "--threshold": thresholdDB = value
        case "--min-duration": minSilenceDuration = value
        case "--padding": padding = value
        case "--start": startTime = value
        default: endTime = value
        }
    case "--help", "-h":
        print("""
        Usage: silence-detector <file> [options]

        Options:
          --threshold <dB|auto>   RMS threshold in dB, or "auto" for adaptive (default: auto)
          --min-duration <sec>    Minimum silence duration in seconds (default: 0.5)
          --padding <sec>         Padding to keep before/after cuts (default: 0.08)
          --start <sec>           Start analysis at this time (default: file start)
          --end <sec>             End analysis at this time (default: file end)

        Output: JSON to stdout with detected silent time ranges.
        """)
        exit(0)
    default:
        if !arg.hasPrefix("-") {
            filePath = arg
        } else {
            fputs("Unknown option: \(arg)\n", stderr)
            exit(1)
        }
    }
    i += 1
}

guard let path = filePath else {
    fputs("Usage: silence-detector <file> [--threshold auto] [--min-duration 0.5] [--padding 0.08]\n", stderr)
    exit(1)
}

guard FileManager.default.fileExists(atPath: path) else {
    fputs("Error: File not found: \(path)\n", stderr)
    exit(1)
}

guard let result = await analyzeAudio(
    filePath: path,
    thresholdDB: thresholdDB,
    minSilenceDuration: minSilenceDuration,
    padding: padding,
    startTime: startTime,
    endTime: endTime
) else {
    exit(1)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
do {
    let jsonData = try encoder.encode(result)
    print(String(data: jsonData, encoding: .utf8)!)
} catch {
    fputs("Error encoding JSON: \(error)\n", stderr)
    exit(1)
}
