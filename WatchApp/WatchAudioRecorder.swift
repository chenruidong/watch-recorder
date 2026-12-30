import Foundation
import AVFAudio
import WatchKit
import Combine

/// Dedicated off-MainActor audio processing & AAC encoding pipeline owned exclusively by `vadQueue`.
private final class WatchAudioPipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "WatchRecorder.WatchVAD", qos: .utility)
    private let store: LocalSegmentStore

    private var vad: ConversationVAD?
    private var targetPCMFormat: AVAudioFormat?
    private var activeWriter: AVAudioFile?
    private var activeSegmentID: UUID?
    private var activeSegmentStartDate: Date?
    private var activeSegmentURL: URL?
    private var activeFileName: String?
    private var activeMarks: [SegmentMark] = []
    private var activeSampleRate: Double = 16_000
    private var activeBitrate: Int = 24_000
    private var activeWrittenFrames: Int64 = 0
    private var writeErrorLogged: Bool = false
    private var tapBuffersSeen: Int = 0
    private var lastLevelReportTime: Date = .distantPast
    private var lastChargerPollTime: Date = .distantPast

    var onConversationStarted: (@Sendable (Date) -> Void)?
    var onSegmentSaved: (@Sendable (AudioSegmentMetadata?, ConversationSegmentEndReason) -> Void)?
    var onMarkAdded: (@Sendable (Int, Date) -> Void)?
    var onLevelSample: (@Sendable (Float, Float) -> Void)?
    var onPeriodicChargerCheck: (@Sendable () -> Void)?

    init(store: LocalSegmentStore) {
        self.store = store
    }

    func configure(
        inputFormat: AVAudioFormat,
        profile: PowerProfile,
        parameters: VADParameters,
        maxSegmentDuration: TimeInterval
    ) {
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: profile.preferredSampleRate,
            channels: 1,
            interleaved: false
        )!
        let newVAD = ConversationVAD(
            sampleRate: profile.preferredSampleRate,
            parameters: parameters,
            maxSegmentDuration: maxSegmentDuration
        )

        queue.sync {
            self.vad = newVAD
            self.targetPCMFormat = targetFormat
            self.activeSampleRate = profile.preferredSampleRate
            self.activeBitrate = profile.aacBitrate
            self.activeMarks = []
            self.activeWriter = nil
            self.activeSegmentID = nil
            self.activeSegmentStartDate = nil
            self.activeSegmentURL = nil
            self.activeFileName = nil
            self.activeWrittenFrames = 0
            self.writeErrorLogged = false
            self.tapBuffersSeen = 0
            self.lastLevelReportTime = .distantPast
            self.lastChargerPollTime = .distantPast
        }
        store.appendDiagnostic("Audio configured: inSR=\(Int(inputFormat.sampleRate)) ch=\(inputFormat.channelCount) fmt=\(inputFormat.commonFormat.rawValue) -> 16kHz mono (\(profile.rawValue))")
    }

    func updateParameters(_ parameters: VADParameters) {
        queue.async {
            self.vad?.updateParameters(parameters)
        }
    }

    func enqueueBuffer(_ buffer: AVAudioPCMBuffer, capturedAt: Date) {
        let samples = Self.extractMonoFloatSamples(buffer)
        guard !samples.isEmpty else { return }
        let inputRate = buffer.format.sampleRate
        queue.async {
            self.processSamplesOnQueue(samples, inputRate: inputRate, timestamp: capturedAt)
        }
    }

    func addMark(label: String, at now: Date) {
        queue.async {
            let offset: TimeInterval
            if let start = self.activeSegmentStartDate {
                offset = max(0, now.timeIntervalSince(start))
            } else {
                offset = 0
            }
            self.activeMarks.append(SegmentMark(offsetSeconds: offset, createdAt: now, label: label))
            let count = self.activeMarks.count
            self.onMarkAdded?(count, now)
        }
    }

    func finalizeAndReset(reason: ConversationSegmentEndReason) {
        queue.sync {
            if let event = self.vad?.forceEndSegmentIfNeeded(at: Date(), reason: reason) {
                self.handleEventOnQueue(event)
            }
            self.vad?.reset()
            self.activeWriter = nil
            self.activeSegmentID = nil
            self.activeSegmentStartDate = nil
            self.activeSegmentURL = nil
            self.activeFileName = nil
            self.activeMarks = []
            self.activeWrittenFrames = 0
        }
    }

    // MARK: - Queue-Isolated Processing

    private func processSamplesOnQueue(_ rawSamples: [Float], inputRate: Double, timestamp: Date) {
        tapBuffersSeen += 1
        let mono16k = Self.resampleLinear(rawSamples, from: inputRate, to: activeSampleRate)
        guard !mono16k.isEmpty else { return }

        guard let events = vad?.process(samples: mono16k, timestamp: timestamp) else { return }

        if let analysis = vad?.lastAnalysis {
            if tapBuffersSeen == 1 || tapBuffersSeen == 10 || tapBuffersSeen % 120 == 0 {
                store.appendDiagnostic(
                    String(
                        format: "VAD buf#%d rms=%.1fdB floor=%.1fdB snr=%.1fdB ratio=%.2f flat=%.2f zcr=%.3f speech=%@ rec=%@",
                        tapBuffersSeen, analysis.rmsDb, analysis.noiseFloorDb, analysis.snrDb,
                        analysis.speechBandRatio, analysis.spectralFlatness, analysis.zcr,
                        analysis.isClearSpeech ? "Y" : "N",
                        (vad?.isRecording ?? false) ? "Y" : "N"
                    )
                )
            }
            if timestamp.timeIntervalSince(lastLevelReportTime) >= 0.5 {
                lastLevelReportTime = timestamp
                onLevelSample?(analysis.rmsDb, analysis.noiseFloorDb)
            }
        }

        for event in events {
            handleEventOnQueue(event)
        }

        // Background-safe charger check piggybacking on the existing audio callback (~every 5s, zero extra timers).
        if timestamp.timeIntervalSince(lastChargerPollTime) >= 5.0 {
            lastChargerPollTime = timestamp
            onPeriodicChargerCheck?()
        }
    }

    private func handleEventOnQueue(_ event: ConversationGateEvent) {
        switch event {
        case .beginSegment(let preRollSamples, let startedAt, let avgSNR):
            store.appendDiagnostic(String(format: "Segment BEGIN preRoll=%d samples avgSNR=%.1fdB", preRollSamples.count, avgSNR))
            openWriterOnQueue(startedAt: startedAt, preRollSamples: preRollSamples)
            onConversationStarted?(startedAt)

        case .appendSamples(let samples):
            writeSamplesOnQueue(samples)

        case .endSegment(let endedAt, let reason, let avgSNR, let speechRatio):
            let finalized = closeWriterOnQueue(endedAt: endedAt, averageSNRDb: avgSNR, speechRatio: speechRatio, reason: reason)
            onSegmentSaved?(finalized, reason)
        }
    }

    private func openWriterOnQueue(startedAt: Date, preRollSamples: [Float]) {
        let id = UUID()
        let m4aURL = store.audioURL(for: id)
        writeErrorLogged = false

        // Attempt 1: 16 kHz mono AAC-LC with requested compact bitrate (~11–14 MB/hr).
        let primarySettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: activeSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: activeBitrate,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        // Attempt 2: 16 kHz mono AAC-LC letting watchOS CoreAudio pick its preferred bitrate.
        let fallbackAACSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: activeSampleRate,
            AVNumberOfChannelsKey: 1
        ]
        // Attempt 3: 16 kHz mono 16-bit PCM `.wav` (guaranteed fallback if AAC encoder rejects).
        let fallbackPCMSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: activeSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]

        var openedFile: AVAudioFile?
        var chosenURL = m4aURL
        var chosenFileName = "\(id.uuidString).m4a"

        do {
            openedFile = try AVAudioFile(
                forWriting: m4aURL,
                settings: primarySettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch let err1 {
            store.appendDiagnostic("Primary AAC writer failed (\(err1.localizedDescription)); trying default AAC")
            try? FileManager.default.removeItem(at: m4aURL)
            do {
                openedFile = try AVAudioFile(
                    forWriting: m4aURL,
                    settings: fallbackAACSettings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
            } catch let err2 {
                store.appendDiagnostic("Fallback AAC writer failed (\(err2.localizedDescription)); using PCM wav")
                try? FileManager.default.removeItem(at: m4aURL)
                let wavURL = store.baseDirectory.appendingPathComponent("\(id.uuidString).wav")
                chosenURL = wavURL
                chosenFileName = "\(id.uuidString).wav"
                openedFile = try? AVAudioFile(
                    forWriting: wavURL,
                    settings: fallbackPCMSettings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
            }
        }

        guard let file = openedFile else {
            store.appendDiagnostic("ERROR: All audio writers failed for segment \(id.uuidString.prefix(8))")
            activeWriter = nil
            activeSegmentID = nil
            return
        }

        LocalNetworkPolicy.excludeFromBackup(url: chosenURL)
        activeWriter = file
        activeSegmentID = id
        activeSegmentStartDate = startedAt
        activeSegmentURL = chosenURL
        activeFileName = chosenFileName
        activeWrittenFrames = 0

        if !preRollSamples.isEmpty {
            writeSamplesOnQueue(preRollSamples)
        }
    }

    private func writeSamplesOnQueue(_ samples: [Float]) {
        guard let writer = activeWriter, let format = targetPCMFormat, !samples.isEmpty else { return }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        pcmBuffer.frameLength = frameCount
        if let channel = pcmBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                channel.update(from: src.baseAddress!, count: samples.count)
            }
            do {
                try writer.write(from: pcmBuffer)
                activeWrittenFrames += Int64(samples.count)
            } catch {
                if !writeErrorLogged {
                    writeErrorLogged = true
                    store.appendDiagnostic("ERROR writing audio frames: \(error.localizedDescription)")
                }
            }
        }
    }

    private func closeWriterOnQueue(
        endedAt: Date,
        averageSNRDb: Float,
        speechRatio: Float,
        reason: ConversationSegmentEndReason
    ) -> AudioSegmentMetadata? {
        guard let id = activeSegmentID,
              let startedAt = activeSegmentStartDate,
              let url = activeSegmentURL else {
            return nil
        }

        // Release AVAudioFile to flush and finalize the MP4/AAC moov atom on disk.
        activeWriter = nil
        activeSegmentID = nil
        activeSegmentStartDate = nil
        activeSegmentURL = nil
        let fileName = activeFileName ?? "\(id.uuidString).m4a"
        activeFileName = nil
        let marks = activeMarks
        activeMarks = []
        let writtenFrames = activeWrittenFrames
        let duration = max(Double(writtenFrames) / activeSampleRate, endedAt.timeIntervalSince(startedAt))
        activeWrittenFrames = 0

        let exists = FileManager.default.fileExists(atPath: url.path)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        guard exists, duration >= 0.8, fileSize > 0 else {
            store.appendDiagnostic("Dropped short/empty segment (\(reason.rawValue)): frames=\(writtenFrames) dur=\(String(format: "%.2f", duration))s bytes=\(fileSize)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        let sha = (try? LocalNetworkPolicy.sha256Hex(ofFileAt: url)) ?? ""
        guard !sha.isEmpty else {
            store.appendDiagnostic("Dropped segment: SHA-256 empty")
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        let metadata = AudioSegmentMetadata(
            id: id,
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: duration,
            sampleRate: activeSampleRate,
            bitrateBps: activeBitrate,
            fileSizeBytes: fileSize,
            sha256: sha,
            averageSNRDb: averageSNRDb,
            speechRatio: speechRatio,
            marks: marks,
            deviceName: "Apple Watch",
            fileName: fileName
        )
        do {
            try store.saveMetadata(metadata)
            store.appendDiagnostic("Saved segment \(id.uuidString.prefix(8)) (\(reason.rawValue)): dur=\(String(format: "%.1f", duration))s bytes=\(fileSize) sha=\(sha.prefix(8))")
            return metadata
        } catch {
            store.appendDiagnostic("ERROR saving metadata: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Low-CPU Mono Extraction & Linear Resampling

    private static func extractMonoFloatSamples(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return [] }
        if let floatData = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: floatData[0], count: count))
        }
        if let int16Data = buffer.int16ChannelData {
            let ptr = int16Data[0]
            var out = [Float](repeating: 0, count: count)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<count {
                out[i] = Float(ptr[i]) * scale
            }
            return out
        }
        return []
    }

    private static func resampleLinear(_ samples: [Float], from inputRate: Double, to targetRate: Double) -> [Float] {
        guard !samples.isEmpty, inputRate > 0, targetRate > 0 else { return [] }
        if abs(inputRate - targetRate) < 1.0 {
            return samples
        }
        let ratio = inputRate / targetRate
        let outCount = Int(Double(samples.count) / ratio)
        guard outCount > 0 else { return [] }

        // Fast exact integer decimation with boxcar anti-alias averaging (e.g. 48 kHz -> 16 kHz = 3:1).
        let intFactor = Int(ratio.rounded())
        if abs(ratio - Double(intFactor)) < 0.001 && intFactor >= 2 {
            var out = [Float](repeating: 0, count: outCount)
            let inv = 1.0 / Float(intFactor)
            for i in 0..<outCount {
                let base = i * intFactor
                var sum: Float = 0
                for k in 0..<intFactor {
                    sum += samples[base + k]
                }
                out[i] = sum * inv
            }
            return out
        }

        // General linear interpolation fallback (e.g. 44.1 kHz -> 16 kHz).
        var out = [Float](repeating: 0, count: outCount)
        let maxIdx = samples.count - 1
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let s0 = samples[min(idx, maxIdx)]
            let s1 = samples[min(idx + 1, maxIdx)]
            out[i] = s0 + (s1 - s0) * frac
        }
        return out
    }
}

/// Ultra-low-battery always-on conversation recorder for Apple Watch.
@MainActor
public final class WatchAudioRecorder: ObservableObject {
    public enum State: Equatable {
        case idle
        case listening
        case recordingConversation(startedAt: Date)
        case interrupted
        case pausedLowBattery
        case error(String)

        public var isActive: Bool {
            switch self {
            case .listening, .recordingConversation, .interrupted:
                return true
            case .idle, .pausedLowBattery, .error:
                return false
            }
        }
    }

    @Published public private(set) var state: State = .idle {
        didSet {
            if state != oldValue {
                onStateChanged?(oldValue, state)
            }
        }
    }
    @Published public private(set) var pendingSegmentCount: Int = 0
    @Published public private(set) var pendingBytes: Int64 = 0
    @Published public private(set) var segmentsRecordedToday: Int = 0
    @Published public private(set) var speechSecondsCapturedToday: TimeInterval = 0
    @Published public private(set) var activeMarksCount: Int = 0
    @Published public private(set) var currentLevelDb: Float = -65
    @Published public private(set) var currentNoiseFloorDb: Float = -60
    @Published public private(set) var lastStatusNote: String = "Ready"
    @Published public var settings: RecorderSettings {
        didSet {
            RecorderSettingsStore.save(settings)
            pipeline.updateParameters(settings.vadSensitivity.parameters)
        }
    }

    public let store: LocalSegmentStore
    public var onSegmentFinalized: ((AudioSegmentMetadata) -> Void)?
    public var onChargerDetectedWhileMonitoring: (() -> Void)?
    public var onStateChanged: ((State, State) -> Void)?
    public var onPeriodicStatusTick: (() -> Void)?

    private var audioEngine: AVAudioEngine?
    private let pipeline: WatchAudioPipeline
    private var interruptionObserver: NSObjectProtocol?
    private var batteryObserver: NSObjectProtocol?
    private var wantsAlwaysOnMonitoring: Bool = false
    private var statsDayAnchor: Date = Date()
    private var resumeRetryTask: Task<Void, Never>?

    public init(store: LocalSegmentStore = LocalSegmentStore()) {
        self.store = store
        self.settings = RecorderSettingsStore.load()
        self.pipeline = WatchAudioPipeline(store: store)
        bindPipelineCallbacks()
        refreshQueueStats()
        installObservers()
    }

    deinit {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = batteryObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func refreshQueueStats() {
        let pending = store.pendingSegments()
        pendingSegmentCount = pending.count
        pendingBytes = pending.reduce(0) { $0 + $1.fileSizeBytes }
    }

    public func startMonitoring() {
        wantsAlwaysOnMonitoring = true

        if isBatteryCriticallyLow() {
            state = .pausedLowBattery
            lastStatusNote = "Battery below \(settings.autoPauseBelowBatteryPercent)%"
            return
        }

        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if granted {
                    self.beginAudioSessionAndEngine()
                } else {
                    self.wantsAlwaysOnMonitoring = false
                    self.state = .error("Microphone permission denied")
                    self.lastStatusNote = "Allow microphone access in Settings"
                    self.store.appendDiagnostic("Microphone permission DENIED")
                }
            }
        }
    }

    /// Starts monitoring in response to a remote iPhone command and reports whether watchOS allowed
    /// activating the microphone session (watchOS may block new mic activation when the Watch app is backgrounded).
    public func startMonitoringFromRemote() async -> (started: Bool, message: String?) {
        if state.isActive {
            return (true, nil)
        }
        if isBatteryCriticallyLow() {
            state = .pausedLowBattery
            lastStatusNote = "Battery below \(settings.autoPauseBelowBatteryPercent)%"
            return (false, "Watch battery is below \(settings.autoPauseBelowBatteryPercent)%.")
        }

        let granted: Bool = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { ok in
                continuation.resume(returning: ok)
            }
        }
        guard granted else {
            wantsAlwaysOnMonitoring = false
            state = .error("Microphone permission denied")
            lastStatusNote = "Allow microphone access in Settings"
            store.appendDiagnostic("Remote start failed: microphone permission denied")
            return (false, "Allow microphone permission on Apple Watch first.")
        }

        wantsAlwaysOnMonitoring = true
        if beginAudioSessionAndEngine(allowRetryOnFailure: true) {
            store.appendDiagnostic("Remote start succeeded: monitoring active")
            return (true, nil)
        } else {
            wantsAlwaysOnMonitoring = false
            if state != .idle {
                state = .idle
            }
            lastStatusNote = "Open Watch app to start mic"
            store.appendDiagnostic("Remote start deferred: watchOS blocked background mic activation")
            return (false, "watchOS requires opening WatchRecorder on your Watch to start the mic; it will auto-start as soon as you open it.")
        }
    }

    public func stopMonitoring(reason: ConversationSegmentEndReason = .manualStop) {
        wantsAlwaysOnMonitoring = false
        resumeRetryTask?.cancel()
        resumeRetryTask = nil
        tearDownEngine(finalizeReason: reason)
        if reason == .lowBattery {
            state = .pausedLowBattery
            lastStatusNote = "Paused to preserve battery"
        } else {
            state = .idle
            lastStatusNote = "Stopped"
        }
        refreshQueueStats()
    }

    /// Retries resuming audio monitoring if it was paused by an interruption and hasn't recovered yet.
    public func retryResumeIfInterrupted() {
        guard wantsAlwaysOnMonitoring, state == .interrupted else { return }
        guard !isBatteryCriticallyLow() else {
            state = .pausedLowBattery
            return
        }
        resumeRetryTask?.cancel()
        resumeRetryTask = nil
        store.appendDiagnostic("Retrying audio session resume on foreground")
        _ = beginAudioSessionAndEngine()
    }

    /// Flushes and saves any open speech clip without deactivating `AVAudioSession` yet,
    /// so watchOS keeps the process awake long enough for the immediate local Wi-Fi charger upload.
    public func finalizePendingSegmentKeepSessionAwake() {
        pipeline.finalizeAndReset(reason: .manualStop)
        refreshQueueStats()
    }

    /// Adds a timestamped Mark to the current conversation (tap-to-mark while monitoring).
    public func addMark(label: String = "Marked moment") {
        WKInterfaceDevice.current().play(.click)
        pipeline.addMark(label: label, at: Date())
    }

    // MARK: - Pipeline Wiring & Audio Engine Setup

    private func bindPipelineCallbacks() {
        pipeline.onConversationStarted = { [weak self] startedAt in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state = .recordingConversation(startedAt: startedAt)
                self.lastStatusNote = "Capturing conversation"
            }
        }

        pipeline.onSegmentSaved = { [weak self] finalized, reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resetDailyStatsIfNeeded()
                if let meta = finalized {
                    self.segmentsRecordedToday += 1
                    self.speechSecondsCapturedToday += meta.durationSeconds
                    self.refreshQueueStats()
                    self.onSegmentFinalized?(meta)
                    self.lastStatusNote = "Saved \(DurationFormatting.short(meta.durationSeconds)) clip"
                }
                self.activeMarksCount = 0
                if reason == .silenceHangover && self.wantsAlwaysOnMonitoring {
                    self.state = .listening
                }
            }
        }

        pipeline.onMarkAdded = { [weak self] count, when in
            Task { @MainActor [weak self] in
                self?.activeMarksCount = count
                self?.lastStatusNote = "Marked at \(Self.shortTime(when))"
            }
        }

        pipeline.onLevelSample = { [weak self] rmsDb, floorDb in
            Task { @MainActor [weak self] in
                self?.currentLevelDb = rmsDb
                self?.currentNoiseFloorDb = floorDb
            }
        }

        pipeline.onPeriodicChargerCheck = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resetDailyStatsIfNeeded()
                let dev = WKInterfaceDevice.current()
                dev.isBatteryMonitoringEnabled = true
                if (dev.batteryState == .charging || dev.batteryState == .full),
                   self.settings.autoSyncWhileCharging {
                    self.store.appendDiagnostic("Charger detected during active monitoring -> finalizing & syncing")
                    self.onChargerDetectedWhileMonitoring?()
                } else {
                    self.onPeriodicStatusTick?()
                }
            }
        }
    }

    @discardableResult
    private func beginAudioSessionAndEngine(allowRetryOnFailure: Bool = false) -> Bool {
        let session = AVAudioSession.sharedInstance()
        let profile = settings.powerProfile

        do {
            try session.setCategory(.record, mode: .default, options: [])
            try session.setActive(true, options: [])

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 else {
                if !allowRetryOnFailure {
                    state = .error("Microphone unavailable")
                }
                store.appendDiagnostic("ERROR: inputFormat sampleRate == 0")
                return false
            }

            pipeline.configure(
                inputFormat: inputFormat,
                profile: profile,
                parameters: settings.vadSensitivity.parameters,
                maxSegmentDuration: settings.maxSegmentDuration
            )

            // Large tap buffer matching the low-power IO duration (~256 ms in Super Power Saver).
            let tapFrames = AVAudioFrameCount(max(1024, Int(inputFormat.sampleRate * profile.preferredIOBufferDuration)))
            let audioPipeline = self.pipeline
            inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { buffer, _ in
                audioPipeline.enqueueBuffer(buffer, capturedAt: Date())
            }

            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            self.resumeRetryTask?.cancel()
            self.resumeRetryTask = nil
            self.state = .listening
            self.activeMarksCount = 0
            self.lastStatusNote = "Listening (\(profile.displayName))"
            WKInterfaceDevice.current().play(.start)
            return true
        } catch {
            if !allowRetryOnFailure {
                state = .error(error.localizedDescription)
                lastStatusNote = "Audio error"
            }
            store.appendDiagnostic("ERROR starting audio engine: \(error.localizedDescription)")
            return false
        }
    }

    private func tearDownEngine(finalizeReason: ConversationSegmentEndReason) {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        pipeline.finalizeAndReset(reason: finalizeReason)
    }

    // MARK: - Interruptions & Battery Observers

    private func installObservers() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeValue: typeValue, optionsValue: optionsValue)
            }
        }

        batteryObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("WKInterfaceDeviceBatteryLevelDidChangeNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.wantsAlwaysOnMonitoring && self.state.isActive && self.isBatteryCriticallyLow() {
                    self.stopMonitoring(reason: .lowBattery)
                }
            }
        }
    }

    private func handleInterruption(typeValue: UInt?, optionsValue: UInt?) {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            if state.isActive {
                tearDownEngine(finalizeReason: .systemInterruption)
                state = .interrupted
                lastStatusNote = "Interrupted — will auto-resume"
                store.appendDiagnostic("Audio session interrupted")
            }
        case .ended:
            guard wantsAlwaysOnMonitoring else { return }
            if isBatteryCriticallyLow() {
                state = .pausedLowBattery
                return
            }
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue ?? 0)
            if options.contains(.shouldResume) || state == .interrupted {
                scheduleInterruptionResumeRetries()
            }
        @unknown default:
            break
        }
    }

    private func scheduleInterruptionResumeRetries() {
        resumeRetryTask?.cancel()
        resumeRetryTask = Task { @MainActor [weak self] in
            let delaysSeconds: [UInt64] = [1, 3, 8, 15]
            for (index, delay) in delaysSeconds.enumerated() {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled, let self, self.wantsAlwaysOnMonitoring else { return }
                if self.isBatteryCriticallyLow() {
                    self.state = .pausedLowBattery
                    return
                }
                let isLastAttempt = (index == delaysSeconds.count - 1)
                self.store.appendDiagnostic("Audio session auto-resume attempt \(index + 1)/\(delaysSeconds.count)")
                if self.beginAudioSessionAndEngine(allowRetryOnFailure: !isLastAttempt) {
                    self.store.appendDiagnostic("Audio session resumed after interruption")
                    return
                }
            }
        }
    }

    private func resetDailyStatsIfNeeded() {
        let now = Date()
        if !Calendar.current.isDate(statsDayAnchor, inSameDayAs: now) {
            statsDayAnchor = now
            segmentsRecordedToday = 0
            speechSecondsCapturedToday = 0
        }
    }

    private func isBatteryCriticallyLow() -> Bool {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let batteryState = device.batteryState
        guard level >= 0 else { return false }
        guard batteryState == .unplugged else { return false }
        return Int((level * 100).rounded()) < settings.autoPauseBelowBatteryPercent
    }

    private static func shortTime(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        fmt.dateStyle = .none
        return fmt.string(from: date)
    }
}
