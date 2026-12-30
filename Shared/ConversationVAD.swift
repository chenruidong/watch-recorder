import Foundation
import Accelerate

/// Diagnostic metrics produced for each short analysis frame.
public struct VADFrameAnalysis: Sendable, Equatable {
    public let rmsDb: Float
    public let noiseFloorDb: Float
    public let snrDb: Float
    public let speechBandRatio: Float
    public let spectralFlatness: Float
    public let zcr: Float
    public let ranSpectralStage: Bool
    public let isClearSpeech: Bool
}

public enum ConversationSegmentEndReason: String, Sendable {
    case silenceHangover
    case maxDurationRollover
    case manualStop
    case systemInterruption
    case lowBattery
}

public enum ConversationGateEvent: Sendable {
    /// Confirmed clear conversation started; includes pre-roll PCM samples so the first words aren't clipped.
    case beginSegment(preRollSamples: [Float], startedAt: Date, averageSNRDb: Float)
    /// Ongoing PCM samples to append to the active AAC file.
    case appendSamples([Float])
    /// Active conversation segment finished and should be finalized & queued for nighttime sync.
    case endSegment(endedAt: Date, reason: ConversationSegmentEndReason, averageSNRDb: Float, speechRatio: Float)
}

/// Ultra-low-power, two-stage clear-conversation detector built on Apple `Accelerate` (`vDSP`).
///
/// Stage 1 (microseconds): RMS dBFS + asymmetric adaptive noise floor. Quiet audio exits immediately
/// without ever running an FFT or touching disk.
/// Stage 2 (only on energetic frames): Real FFT speech-band energy ratio (300–3400 Hz),
/// Wiener spectral flatness (rejects broadband noise/fabric rub AND pure alarm beeps),
/// and Zero-Crossing Rate.
///
/// A ring-buffered pre-roll + sustained conversation confirmation window ensures transient
/// noises (coughs, door slams, wrist taps) never start a recording, while hangover timing keeps
/// back-and-forth conversations intact through natural pauses.
public final class ConversationVAD {
    public private(set) var parameters: VADParameters
    public let sampleRate: Double
    public let maxSegmentDuration: TimeInterval

    public private(set) var isRecording: Bool = false
    public private(set) var noiseFloorDb: Float = -60.0
    public private(set) var lastAnalysis: VADFrameAnalysis?

    private let frameSize: Int = 512 // 32 ms at 16 kHz (power of 2 for vDSP FFT)
    private let log2n: vDSP_Length = 9
    private var fftSetup: FFTSetup?
    private var hannWindow: [Float]

    // Pre-roll circular buffer (stored in RAM only while listening)
    private var preRollBuffer: [Float] = []
    private var preRollWriteIndex: Int = 0
    private var preRollCount: Int = 0
    private var preRollCapacity: Int

    // Sliding confirmation history of (frameDuration, isSpeech, snrDb)
    private struct SpeechEvidence {
        let duration: TimeInterval
        let isSpeech: Bool
        let snrDb: Float
    }
    private var evidenceWindow: [SpeechEvidence] = []
    private var evidenceWindowDuration: TimeInterval = 0

    // Remainder PCM samples between incoming hardware IO chunks
    private var pendingSamples: [Float] = []

    // Active recording accounting
    private var activeSegmentStartDate: Date?
    private var activeSegmentDuration: TimeInterval = 0
    private var trailingSilenceDuration: TimeInterval = 0
    private var activeFrameCount: Int = 0
    private var activeSpeechFrameCount: Int = 0
    private var activeSNRAccumulator: Float = 0
    private var activeSNRCount: Int = 0
    private var noiseFloorInitialized: Bool = false

    public init(
        sampleRate: Double = 16_000,
        parameters: VADParameters = VADSensitivity.balanced.parameters,
        maxSegmentDuration: TimeInterval = 15 * 60
    ) {
        self.sampleRate = sampleRate
        self.parameters = parameters
        self.maxSegmentDuration = maxSegmentDuration
        self.fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        self.hannWindow = [Float](repeating: 0, count: frameSize)
        vDSP_hann_window(&self.hannWindow, vDSP_Length(frameSize), Int32(vDSP_HANN_NORM))

        self.preRollCapacity = max(frameSize, Int(sampleRate * parameters.preRollDuration))
        self.preRollBuffer = [Float](repeating: 0, count: self.preRollCapacity)
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    public func updateParameters(_ newParameters: VADParameters) {
        self.parameters = newParameters
        let newCap = max(frameSize, Int(sampleRate * newParameters.preRollDuration))
        if newCap != preRollCapacity {
            preRollCapacity = newCap
            preRollBuffer = [Float](repeating: 0, count: newCap)
            preRollWriteIndex = 0
            preRollCount = 0
        }
    }

    public func reset() {
        isRecording = false
        noiseFloorDb = -60.0
        noiseFloorInitialized = false
        lastAnalysis = nil
        preRollWriteIndex = 0
        preRollCount = 0
        evidenceWindow.removeAll(keepingCapacity: true)
        evidenceWindowDuration = 0
        pendingSamples.removeAll(keepingCapacity: true)
        activeSegmentStartDate = nil
        activeSegmentDuration = 0
        trailingSilenceDuration = 0
        activeFrameCount = 0
        activeSpeechFrameCount = 0
        activeSNRAccumulator = 0
        activeSNRCount = 0
    }

    /// Feeds a buffer of mono Float32 PCM samples captured ending at `timestamp`.
    /// Returns ordered state-machine events to drive the hardware AAC writer.
    public func process(samples: [Float], timestamp: Date = Date()) -> [ConversationGateEvent] {
        guard !samples.isEmpty else { return [] }
        pendingSamples.append(contentsOf: samples)

        var events: [ConversationGateEvent] = []
        let frameDuration = Double(frameSize) / sampleRate
        let totalFrames = pendingSamples.count / frameSize
        guard totalFrames > 0 else { return [] }

        let totalBatchDuration = Double(totalFrames) * frameDuration
        var offset = 0
        var framesProcessed = 0

        while offset + frameSize <= pendingSamples.count {
            let frame = Array(pendingSamples[offset..<(offset + frameSize)])
            offset += frameSize
            framesProcessed += 1

            let frameEndTime = timestamp.addingTimeInterval(-totalBatchDuration + Double(framesProcessed) * frameDuration)
            let analysis = analyzeFrame(frame)
            lastAnalysis = analysis

            if isRecording {
                activeSegmentDuration += frameDuration
                activeFrameCount += 1
                if analysis.isClearSpeech {
                    activeSpeechFrameCount += 1
                    activeSNRAccumulator += max(0, analysis.snrDb)
                    activeSNRCount += 1
                    trailingSilenceDuration = 0
                } else {
                    trailingSilenceDuration += frameDuration
                }

                appendOrCoalesceSamples(frame, into: &events)

                if trailingSilenceDuration >= parameters.hangoverDuration {
                    events.append(finishActiveSegment(endedAt: frameEndTime, reason: .silenceHangover))
                } else if activeSegmentDuration >= maxSegmentDuration {
                    events.append(finishActiveSegment(endedAt: frameEndTime, reason: .maxDurationRollover))
                    // If conversation is still actively happening right at the chunk boundary,
                    // immediately roll over into a fresh segment without losing speech.
                    if analysis.isClearSpeech {
                        let rolloverSNR = max(0, analysis.snrDb)
                        startActiveSegment(startedAt: frameEndTime, initialSNRDb: rolloverSNR)
                        events.append(.beginSegment(preRollSamples: [], startedAt: frameEndTime, averageSNRDb: rolloverSNR))
                    }
                }
            } else {
                appendToPreRoll(frame)
                recordEvidence(duration: frameDuration, isSpeech: analysis.isClearSpeech, snrDb: analysis.snrDb)

                let confirmedSpeechDuration = evidenceWindow.reduce(0.0) { $0 + ($1.isSpeech ? $1.duration : 0) }
                if confirmedSpeechDuration >= parameters.confirmationDuration {
                    let preRoll = drainPreRoll()
                    let preRollDuration = Double(preRoll.count) / sampleRate
                    let segmentStart = frameEndTime.addingTimeInterval(-preRollDuration)
                    let speechEntries = evidenceWindow.filter(\.isSpeech)
                    let avgSNR: Float = speechEntries.isEmpty
                        ? max(0, analysis.snrDb)
                        : speechEntries.reduce(0) { $0 + max(0, $1.snrDb) } / Float(speechEntries.count)

                    startActiveSegment(startedAt: segmentStart, initialSNRDb: avgSNR)
                    activeSegmentDuration = preRollDuration
                    activeFrameCount = max(1, preRoll.count / frameSize)
                    activeSpeechFrameCount = max(1, speechEntries.count)
                    evidenceWindow.removeAll(keepingCapacity: true)
                    evidenceWindowDuration = 0

                    events.append(.beginSegment(preRollSamples: preRoll, startedAt: segmentStart, averageSNRDb: avgSNR))
                }
            }
        }

        if offset > 0 {
            pendingSamples.removeFirst(offset)
        }
        return events
    }

    /// Explicitly finalizes any currently active segment (e.g., user stop, interruption, low battery).
    public func forceEndSegmentIfNeeded(
        at timestamp: Date = Date(),
        reason: ConversationSegmentEndReason
    ) -> ConversationGateEvent? {
        guard isRecording else { return nil }
        return finishActiveSegment(endedAt: timestamp, reason: reason)
    }

    /// Evaluates a single 512-sample frame with Stage 1 energy gating and Stage 2 spectral validation.
    public func analyzeFrame(_ frame: [Float]) -> VADFrameAnalysis {
        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(frame.count))
        let rmsDb: Float = 20.0 * log10f(max(rms, 1e-7))

        if !noiseFloorInitialized {
            noiseFloorDb = min(max(rmsDb, -75.0), -35.0)
            noiseFloorInitialized = true
        }

        let snrDb = rmsDb - noiseFloorDb
        let energyThreshold = max(parameters.minAbsoluteDb, noiseFloorDb + parameters.snrMarginDb)

        // Stage 1: fast reject — zero FFT work during silence/low background hum.
        if rmsDb < energyThreshold {
            updateNoiseFloor(with: rmsDb, isLikelySpeech: false)
            return VADFrameAnalysis(
                rmsDb: rmsDb,
                noiseFloorDb: noiseFloorDb,
                snrDb: snrDb,
                speechBandRatio: 0,
                spectralFlatness: 1,
                zcr: 0,
                ranSpectralStage: false,
                isClearSpeech: false
            )
        }

        // Stage 2: lightweight spectral + ZCR clear-speech validation.
        let zcr = computeZCR(frame)
        let (speechBandRatio, spectralFlatness, singlePeakRatio) = computeSpectralFeatures(frame)

        let isClearSpeech =
            speechBandRatio >= parameters.minSpeechBandRatio &&
            spectralFlatness <= parameters.maxSpectralFlatness &&
            singlePeakRatio <= parameters.maxSinglePeakRatio &&
            zcr >= parameters.minZCR &&
            zcr <= parameters.maxZCR

        updateNoiseFloor(with: rmsDb, isLikelySpeech: isClearSpeech)

        return VADFrameAnalysis(
            rmsDb: rmsDb,
            noiseFloorDb: noiseFloorDb,
            snrDb: snrDb,
            speechBandRatio: speechBandRatio,
            spectralFlatness: spectralFlatness,
            zcr: zcr,
            ranSpectralStage: true,
            isClearSpeech: isClearSpeech
        )
    }

    // MARK: - Private DSP & State Helpers

    private func updateNoiseFloor(with rmsDb: Float, isLikelySpeech: Bool) {
        let clamped = min(max(rmsDb, -80.0), -25.0)
        if clamped < noiseFloorDb {
            // Track quieter environments quickly.
            noiseFloorDb = noiseFloorDb * 0.90 + clamped * 0.10
        } else if !isLikelySpeech {
            // Adapt gently upward to steady background noise (e.g. walking into a cafe),
            // but never let clear speech pull the noise floor up rapidly.
            noiseFloorDb = noiseFloorDb * 0.985 + clamped * 0.015
        } else {
            noiseFloorDb = noiseFloorDb * 0.999 + clamped * 0.001
        }
    }

    private func computeZCR(_ frame: [Float]) -> Float {
        guard frame.count > 1 else { return 0 }
        var crossings = 0
        var prev = frame[0]
        for i in 1..<frame.count {
            let cur = frame[i]
            if (prev >= 0 && cur < 0) || (prev < 0 && cur >= 0) {
                crossings += 1
            }
            prev = cur
        }
        return Float(crossings) / Float(frame.count - 1)
    }

    private func computeSpectralFeatures(_ frame: [Float]) -> (speechBandRatio: Float, flatness: Float, singlePeakRatio: Float) {
        guard let fftSetup else { return (0, 1, 1) }

        var windowed = [Float](repeating: 0, count: frameSize)
        vDSP_vmul(frame, 1, hannWindow, 1, &windowed, 1, vDSP_Length(frameSize))

        let halfN = frameSize / 2
        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)

        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                windowed.withUnsafeBufferPointer { winPtr in
                    winPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            }
        }

        var magnitudes = [Float](repeating: 0, count: halfN)
        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfN))
            }
        }

        let binHz = Float(sampleRate) / Float(frameSize)
        let minTotalBin = max(1, Int(60.0 / binHz))
        let speechLowBin = max(1, Int(180.0 / binHz))
        let speechHighBin = min(halfN - 1, Int(3400.0 / binHz))

        var totalPower: Float = 0
        for bin in minTotalBin..<halfN {
            totalPower += magnitudes[bin]
        }
        guard totalPower > 1e-12, speechHighBin > speechLowBin else {
            return (0, 1, 1)
        }

        var speechPower: Float = 0
        var logSum: Float = 0
        var peakBin = speechLowBin
        var peakMag: Float = -1
        let speechBinCount = speechHighBin - speechLowBin + 1
        let eps: Float = 1e-12

        for bin in speechLowBin...speechHighBin {
            let p = magnitudes[bin]
            speechPower += p
            logSum += logf(max(p, eps))
            if p > peakMag {
                peakMag = p
                peakBin = bin
            }
        }

        let peakLo = max(speechLowBin, peakBin - 1)
        let peakHi = min(speechHighBin, peakBin + 1)
        var peak3Power: Float = 0
        for bin in peakLo...peakHi {
            peak3Power += magnitudes[bin]
        }

        let speechBandRatio = speechPower / totalPower
        let arithmeticMean = speechPower / Float(speechBinCount)
        let geometricMean = expf(logSum / Float(speechBinCount))
        let flatness = arithmeticMean > eps ? min(1.0, max(0.0, geometricMean / arithmeticMean)) : 1.0
        let singlePeakRatio = speechPower > eps ? min(1.0, max(0.0, peak3Power / speechPower)) : 1.0

        return (speechBandRatio, flatness, singlePeakRatio)
    }

    private func appendToPreRoll(_ frame: [Float]) {
        for sample in frame {
            preRollBuffer[preRollWriteIndex] = sample
            preRollWriteIndex = (preRollWriteIndex + 1) % preRollCapacity
            if preRollCount < preRollCapacity {
                preRollCount += 1
            }
        }
    }

    private func drainPreRoll() -> [Float] {
        guard preRollCount > 0 else { return [] }
        var out = [Float]()
        out.reserveCapacity(preRollCount)
        let start = (preRollWriteIndex - preRollCount + preRollCapacity) % preRollCapacity
        if start + preRollCount <= preRollCapacity {
            out.append(contentsOf: preRollBuffer[start..<(start + preRollCount)])
        } else {
            let firstPart = preRollCapacity - start
            out.append(contentsOf: preRollBuffer[start..<preRollCapacity])
            out.append(contentsOf: preRollBuffer[0..<(preRollCount - firstPart)])
        }
        preRollWriteIndex = 0
        preRollCount = 0
        return out
    }

    private func recordEvidence(duration: TimeInterval, isSpeech: Bool, snrDb: Float) {
        evidenceWindow.append(SpeechEvidence(duration: duration, isSpeech: isSpeech, snrDb: snrDb))
        evidenceWindowDuration += duration
        while evidenceWindowDuration > parameters.confirmationWindow && !evidenceWindow.isEmpty {
            let removed = evidenceWindow.removeFirst()
            evidenceWindowDuration -= removed.duration
        }
    }

    private func startActiveSegment(startedAt: Date, initialSNRDb: Float) {
        isRecording = true
        activeSegmentStartDate = startedAt
        activeSegmentDuration = 0
        trailingSilenceDuration = 0
        activeFrameCount = 0
        activeSpeechFrameCount = 0
        activeSNRAccumulator = initialSNRDb
        activeSNRCount = 1
    }

    private func finishActiveSegment(
        endedAt: Date,
        reason: ConversationSegmentEndReason
    ) -> ConversationGateEvent {
        isRecording = false
        let avgSNR = activeSNRCount > 0 ? (activeSNRAccumulator / Float(activeSNRCount)) : 0
        let ratio = activeFrameCount > 0 ? Float(activeSpeechFrameCount) / Float(activeFrameCount) : 0
        activeSegmentStartDate = nil
        activeSegmentDuration = 0
        trailingSilenceDuration = 0
        activeFrameCount = 0
        activeSpeechFrameCount = 0
        activeSNRAccumulator = 0
        activeSNRCount = 0
        return .endSegment(endedAt: endedAt, reason: reason, averageSNRDb: avgSNR, speechRatio: ratio)
    }

    private func appendOrCoalesceSamples(_ frame: [Float], into events: inout [ConversationGateEvent]) {
        if case .appendSamples(var existing)? = events.last {
            existing.append(contentsOf: frame)
            events[events.count - 1] = .appendSamples(existing)
        } else {
            events.append(.appendSamples(frame))
        }
    }
}
