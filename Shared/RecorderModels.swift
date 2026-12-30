import Foundation

/// Controls how aggressively the Watch filters out ambient sound and transient noise
/// before waking the AAC encoder and committing audio to flash storage.
public enum VADSensitivity: String, Codable, CaseIterable, Identifiable, Sendable {
    case strict
    case balanced
    case sensitive

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .strict: return "Strict (Clear Speech Only)"
        case .balanced: return "Balanced (Recommended)"
        case .sensitive: return "Sensitive (Quiet Voices)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .strict: return "Strict"
        case .balanced: return "Balanced"
        case .sensitive: return "Sensitive"
        }
    }

    public var summary: String {
        switch self {
        case .strict:
            return "Requires louder, sustained close speech. Best battery life in noisy rooms."
        case .balanced:
            return "Captures clear nearby conversations while ignoring background hum and brief bumps."
        case .sensitive:
            return "Picks up softer voices or speakers further away, with slightly more segments."
        }
    }

    public var parameters: VADParameters {
        switch self {
        case .strict:
            return VADParameters(
                minAbsoluteDb: -42.0,
                snrMarginDb: 11.0,
                minSpeechBandRatio: 0.62,
                maxSpectralFlatness: 0.42,
                maxSinglePeakRatio: 0.86,
                minZCR: 0.02,
                maxZCR: 0.30,
                confirmationDuration: 1.4,
                confirmationWindow: 2.4,
                hangoverDuration: 7.0,
                preRollDuration: 2.5
            )
        case .balanced:
            return VADParameters(
                minAbsoluteDb: -50.0,
                snrMarginDb: 7.5,
                minSpeechBandRatio: 0.48,
                maxSpectralFlatness: 0.55,
                maxSinglePeakRatio: 0.90,
                minZCR: 0.012,
                maxZCR: 0.36,
                confirmationDuration: 0.8,
                confirmationWindow: 2.4,
                hangoverDuration: 8.0,
                preRollDuration: 2.5
            )
        case .sensitive:
            return VADParameters(
                minAbsoluteDb: -55.0,
                snrMarginDb: 5.5,
                minSpeechBandRatio: 0.42,
                maxSpectralFlatness: 0.62,
                maxSinglePeakRatio: 0.93,
                minZCR: 0.01,
                maxZCR: 0.38,
                confirmationDuration: 0.6,
                confirmationWindow: 2.2,
                hangoverDuration: 9.0,
                preRollDuration: 2.5
            )
        }
    }
}

public struct VADParameters: Equatable, Codable, Sendable {
    /// Absolute RMS dBFS floor below which audio is always treated as silence.
    public var minAbsoluteDb: Float
    /// Required dB margin above the adaptive ambient noise floor.
    public var snrMarginDb: Float
    /// Minimum fraction of spectral energy inside 180–3400 Hz human speech band (F0 + F1–F3 formants).
    public var minSpeechBandRatio: Float
    /// Maximum Wiener spectral flatness (rejects broadband white/pink noise, rain, cloth rub).
    public var maxSpectralFlatness: Float
    /// Maximum fraction of speech-band energy in a single 3-bin peak (rejects pure alarm tones/beeps).
    public var maxSinglePeakRatio: Float
    /// Minimum zero-crossing rate for voiced/unvoiced speech.
    public var minZCR: Float
    /// Maximum zero-crossing rate (rejects high-frequency hiss and clicks).
    public var maxZCR: Float
    /// Cumulative clear-speech seconds needed inside `confirmationWindow` to open a recording.
    public var confirmationDuration: TimeInterval
    /// Sliding window length used to confirm a sustained conversation vs a stray noise.
    public var confirmationWindow: TimeInterval
    /// Seconds of trailing silence to keep recording before closing a conversation segment.
    public var hangoverDuration: TimeInterval
    /// Seconds of pre-roll PCM retained in RAM so the beginning of the first sentence isn't clipped.
    public var preRollDuration: TimeInterval

    public init(
        minAbsoluteDb: Float,
        snrMarginDb: Float,
        minSpeechBandRatio: Float,
        maxSpectralFlatness: Float,
        maxSinglePeakRatio: Float,
        minZCR: Float,
        maxZCR: Float,
        confirmationDuration: TimeInterval,
        confirmationWindow: TimeInterval,
        hangoverDuration: TimeInterval,
        preRollDuration: TimeInterval
    ) {
        self.minAbsoluteDb = minAbsoluteDb
        self.snrMarginDb = snrMarginDb
        self.minSpeechBandRatio = minSpeechBandRatio
        self.maxSpectralFlatness = maxSpectralFlatness
        self.maxSinglePeakRatio = maxSinglePeakRatio
        self.minZCR = minZCR
        self.maxZCR = maxZCR
        self.confirmationDuration = confirmationDuration
        self.confirmationWindow = confirmationWindow
        self.hangoverDuration = hangoverDuration
        self.preRollDuration = preRollDuration
    }
}

/// Hardware capture profile tuned for Apple Watch all-day battery life.
/// Large IO buffers reduce audio thread CPU wakeups ~4-10x, and 16 kHz mono AAC matches
/// speech recognition's native bandwidth (~11-14 MB/hr).
public enum PowerProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case superPowerSaver
    case balanced

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .superPowerSaver: return "Super Power Saver"
        case .balanced: return "Standard"
        }
    }

    public var preferredSampleRate: Double { 16_000 }

    /// Preferred audio hardware IO buffer duration in seconds.
    public var preferredIOBufferDuration: TimeInterval {
        switch self {
        case .superPowerSaver: return 0.256
        case .balanced: return 0.128
        }
    }

    /// AAC-LC mono bitrate in bits per second (~10.8 MB/hr vs ~14.4 MB/hr).
    public var aacBitrate: Int {
        switch self {
        case .superPowerSaver: return 24_000
        case .balanced: return 32_000
        }
    }

    public var approxMBPerHour: Double {
        Double(aacBitrate) * 3600.0 / 8.0 / 1_000_000.0
    }
}

public struct RecorderSettings: Codable, Equatable, Sendable {
    public var macHost: String
    public var macFallbackHosts: [String]
    public var macPort: UInt16
    public var pairingToken: String
    public var autoSyncWhileCharging: Bool
    public var allowPhoneRelayFallback: Bool
    /// When true, Watch hands clips to iPhone first so iPhone runs local `tinyasr` transcription
    /// in the background for instant review (Delete irrelevant clips on iPhone, Keep useful ones for Mac Whisper).
    public var preferPhoneTriage: Bool
    public var vadSensitivity: VADSensitivity
    public var powerProfile: PowerProfile
    public var maxSegmentMinutes: Int
    public var conversationMergeGapMinutes: Int
    public var autoPauseBelowBatteryPercent: Int

    public init(
        macHost: String = "",
        macFallbackHosts: [String] = [],
        macPort: UInt16 = SyncProtocol.defaultPort,
        pairingToken: String = "",
        autoSyncWhileCharging: Bool = true,
        allowPhoneRelayFallback: Bool = true,
        preferPhoneTriage: Bool = true,
        vadSensitivity: VADSensitivity = .balanced,
        powerProfile: PowerProfile = .superPowerSaver,
        maxSegmentMinutes: Int = 15,
        conversationMergeGapMinutes: Int = 5,
        autoPauseBelowBatteryPercent: Int = 15
    ) {
        self.macHost = macHost
        self.macFallbackHosts = macFallbackHosts
        self.macPort = macPort
        self.pairingToken = pairingToken
        self.autoSyncWhileCharging = autoSyncWhileCharging
        self.allowPhoneRelayFallback = allowPhoneRelayFallback
        self.preferPhoneTriage = preferPhoneTriage
        self.vadSensitivity = vadSensitivity
        self.powerProfile = powerProfile
        self.maxSegmentMinutes = maxSegmentMinutes
        self.conversationMergeGapMinutes = conversationMergeGapMinutes
        self.autoPauseBelowBatteryPercent = autoPauseBelowBatteryPercent
    }

    private enum CodingKeys: String, CodingKey {
        case macHost, macFallbackHosts, macPort, pairingToken
        case autoSyncWhileCharging, allowPhoneRelayFallback, preferPhoneTriage
        case vadSensitivity, powerProfile, maxSegmentMinutes
        case conversationMergeGapMinutes, autoPauseBelowBatteryPercent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macHost = try c.decodeIfPresent(String.self, forKey: .macHost) ?? ""
        macFallbackHosts = try c.decodeIfPresent([String].self, forKey: .macFallbackHosts) ?? []
        macPort = try c.decodeIfPresent(UInt16.self, forKey: .macPort) ?? SyncProtocol.defaultPort
        pairingToken = try c.decodeIfPresent(String.self, forKey: .pairingToken) ?? ""
        autoSyncWhileCharging = try c.decodeIfPresent(Bool.self, forKey: .autoSyncWhileCharging) ?? true
        allowPhoneRelayFallback = try c.decodeIfPresent(Bool.self, forKey: .allowPhoneRelayFallback) ?? true
        preferPhoneTriage = try c.decodeIfPresent(Bool.self, forKey: .preferPhoneTriage) ?? true
        vadSensitivity = try c.decodeIfPresent(VADSensitivity.self, forKey: .vadSensitivity) ?? .balanced
        powerProfile = try c.decodeIfPresent(PowerProfile.self, forKey: .powerProfile) ?? .superPowerSaver
        maxSegmentMinutes = try c.decodeIfPresent(Int.self, forKey: .maxSegmentMinutes) ?? 15
        conversationMergeGapMinutes = try c.decodeIfPresent(Int.self, forKey: .conversationMergeGapMinutes) ?? 5
        autoPauseBelowBatteryPercent = try c.decodeIfPresent(Int.self, forKey: .autoPauseBelowBatteryPercent) ?? 15
    }

    public var maxSegmentDuration: TimeInterval {
        TimeInterval(max(1, maxSegmentMinutes) * 60)
    }

    public var conversationMergeGapSeconds: TimeInterval {
        TimeInterval(max(1, conversationMergeGapMinutes) * 60)
    }

    public var isSyncConfigured: Bool {
        !pairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct SegmentMark: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var offsetSeconds: TimeInterval
    public var createdAt: Date
    public var label: String

    public init(
        id: UUID = UUID(),
        offsetSeconds: TimeInterval,
        createdAt: Date = Date(),
        label: String = "Marked moment"
    ) {
        self.id = id
        self.offsetSeconds = offsetSeconds
        self.createdAt = createdAt
        self.label = label
    }
}

public struct AudioSegmentMetadata: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var startedAt: Date
    public var endedAt: Date
    public var durationSeconds: TimeInterval
    public var sampleRate: Double
    public var bitrateBps: Int
    public var fileSizeBytes: Int64
    public var sha256: String
    public var averageSNRDb: Float
    public var speechRatio: Float
    public var marks: [SegmentMark]
    public var deviceName: String
    public var fileName: String

    public init(
        id: UUID = UUID(),
        startedAt: Date,
        endedAt: Date,
        durationSeconds: TimeInterval,
        sampleRate: Double = 16_000,
        bitrateBps: Int = 24_000,
        fileSizeBytes: Int64 = 0,
        sha256: String = "",
        averageSNRDb: Float = 0,
        speechRatio: Float = 0,
        marks: [SegmentMark] = [],
        deviceName: String = "Apple Watch",
        fileName: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.sampleRate = sampleRate
        self.bitrateBps = bitrateBps
        self.fileSizeBytes = fileSizeBytes
        self.sha256 = sha256
        self.averageSNRDb = averageSNRDb
        self.speechRatio = speechRatio
        self.marks = marks
        self.deviceName = deviceName
        self.fileName = fileName ?? "\(id.uuidString).m4a"
    }
}

public struct TranscriptUtterance: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var segmentID: UUID
    /// Offset in seconds relative to the start of the parent audio segment.
    public var startOffsetSeconds: TimeInterval
    public var endOffsetSeconds: TimeInterval
    /// Absolute wall-clock timestamp of this utterance.
    public var absoluteStart: Date
    public var text: String
    public var confidence: Float?

    public init(
        id: UUID = UUID(),
        segmentID: UUID,
        startOffsetSeconds: TimeInterval,
        endOffsetSeconds: TimeInterval,
        absoluteStart: Date,
        text: String,
        confidence: Float? = nil
    ) {
        self.id = id
        self.segmentID = segmentID
        self.startOffsetSeconds = startOffsetSeconds
        self.endOffsetSeconds = endOffsetSeconds
        self.absoluteStart = absoluteStart
        self.text = text
        self.confidence = confidence
    }
}

public enum ReviewStatus: String, Codable, CaseIterable, Sendable {
    case unreviewed
    case kept
}

public enum TranscriptionState: Codable, Equatable, Sendable {
    case pending
    case transcribing
    case completed
    case failed(String)

    public var isFinished: Bool {
        switch self {
        case .completed, .failed: return true
        case .pending, .transcribing: return false
        }
    }

    public var label: String {
        switch self {
        case .pending: return "Queued for local transcription"
        case .transcribing: return "Transcribing locally…"
        case .completed: return "Transcribed locally"
        case .failed(let message): return "Transcription failed: \(message)"
        }
    }
}

public struct ConversationRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var isCustomTitle: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public var startedAt: Date
    public var endedAt: Date
    public var reviewStatus: ReviewStatus
    public var transcriptionState: TranscriptionState
    public var languageIdentifier: String
    public var segments: [AudioSegmentMetadata]
    public var utterances: [TranscriptUtterance]
    public var transcribedSegmentIDs: Set<UUID>
    public var notes: String

    public init(
        id: UUID = UUID(),
        title: String = "",
        isCustomTitle: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        startedAt: Date,
        endedAt: Date,
        reviewStatus: ReviewStatus = .unreviewed,
        transcriptionState: TranscriptionState = .pending,
        languageIdentifier: String = "en_US",
        segments: [AudioSegmentMetadata],
        utterances: [TranscriptUtterance] = [],
        transcribedSegmentIDs: Set<UUID> = [],
        notes: String = ""
    ) {
        self.id = id
        self.title = title
        self.isCustomTitle = isCustomTitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.reviewStatus = reviewStatus
        self.transcriptionState = transcriptionState
        self.languageIdentifier = languageIdentifier
        self.segments = segments
        self.utterances = utterances
        self.transcribedSegmentIDs = transcribedSegmentIDs
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, isCustomTitle, createdAt, updatedAt, startedAt, endedAt
        case reviewStatus, transcriptionState, languageIdentifier
        case segments, utterances, transcribedSegmentIDs, notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        isCustomTitle = try c.decodeIfPresent(Bool.self, forKey: .isCustomTitle) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decode(Date.self, forKey: .endedAt)
        reviewStatus = try c.decodeIfPresent(ReviewStatus.self, forKey: .reviewStatus) ?? .unreviewed
        transcriptionState = try c.decodeIfPresent(TranscriptionState.self, forKey: .transcriptionState) ?? .pending
        languageIdentifier = try c.decodeIfPresent(String.self, forKey: .languageIdentifier) ?? "en_US"
        segments = try c.decodeIfPresent([AudioSegmentMetadata].self, forKey: .segments) ?? []
        utterances = try c.decodeIfPresent([TranscriptUtterance].self, forKey: .utterances) ?? []
        if let decodedIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .transcribedSegmentIDs) {
            transcribedSegmentIDs = decodedIDs
        } else if transcriptionState == .completed {
            transcribedSegmentIDs = Set(segments.map(\.id))
        } else {
            transcribedSegmentIDs = []
        }
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }

    public var pendingSegmentsForTranscription: [AudioSegmentMetadata] {
        segments
            .filter { !transcribedSegmentIDs.contains($0.id) }
            .sorted { $0.startedAt < $1.startedAt }
    }

    public var remainingTranscriptionDuration: TimeInterval {
        pendingSegmentsForTranscription.reduce(0) { $0 + $1.durationSeconds }
    }

    public var totalAudioDuration: TimeInterval {
        segments.reduce(0) { $0 + $1.durationSeconds }
    }

    public var totalAudioBytes: Int64 {
        segments.reduce(0) { $0 + $1.fileSizeBytes }
    }

    public var allMarks: [(segment: AudioSegmentMetadata, mark: SegmentMark)] {
        segments.flatMap { seg in
            seg.marks.map { (segment: seg, mark: $0) }
        }
    }

    public var fullTranscriptText: String {
        utterances
            .sorted { $0.absoluteStart < $1.absoluteStart }
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var snippet: String {
        let text = fullTranscriptText
        if text.isEmpty {
            switch transcriptionState {
            case .pending: return "Waiting for local transcription…"
            case .transcribing: return "Transcribing locally…"
            case .completed: return "No speech words recognized."
            case .failed(let msg): return "Error: \(msg)"
            }
        }
        if text.count <= 140 { return text }
        return String(text.prefix(137)) + "…"
    }

    public func exportMarkdown() -> String {
        let dateFmt = DateFormatter()
        dateFmt.dateStyle = .medium
        dateFmt.timeStyle = .short

        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm:ss"

        var lines: [String] = []
        lines.append("# \(title.isEmpty ? "Conversation" : title)")
        lines.append("")
        lines.append("- **Started**: \(dateFmt.string(from: startedAt))")
        lines.append("- **Ended**: \(dateFmt.string(from: endedAt))")
        lines.append("- **Audio Duration**: \(DurationFormatting.short(totalAudioDuration))")
        lines.append("- **Status**: \(reviewStatus == .kept ? "Kept" : "Needs Review")")
        lines.append("- **Transcription**: 100% Local (\(languageIdentifier))")
        if !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("## Notes")
            lines.append(notes)
        }
        if !allMarks.isEmpty {
            lines.append("")
            lines.append("## Marks")
            for item in allMarks {
                let markTime = item.segment.startedAt.addingTimeInterval(item.mark.offsetSeconds)
                lines.append("- `\(timeFmt.string(from: markTime))` \(item.mark.label)")
            }
        }
        lines.append("")
        lines.append("## Transcript")
        for utterance in utterances.sorted(by: { $0.absoluteStart < $1.absoluteStart }) {
            lines.append("- `\(timeFmt.string(from: utterance.absoluteStart))` \(utterance.text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Discrete mirrored recorder state published from Apple Watch to the iPhone companion app
/// via low-power coalesced `WatchConnectivity` application context updates.
public enum WatchRecorderMode: String, Codable, Equatable, Sendable {
    case idle
    case listening
    case recordingConversation
    case interrupted
    case pausedLowBattery
    case error

    public var isMonitoring: Bool {
        switch self {
        case .listening, .recordingConversation, .interrupted:
            return true
        case .idle, .pausedLowBattery, .error:
            return false
        }
    }

    public var headline: String {
        switch self {
        case .idle: return "Watch Idle"
        case .listening: return "Watch Listening"
        case .recordingConversation: return "Watch Recording Speech"
        case .interrupted: return "Watch Interrupted"
        case .pausedLowBattery: return "Watch Paused (Low Battery)"
        case .error: return "Watch Recorder Error"
        }
    }
}

public struct WatchStatusSnapshot: Codable, Equatable, Sendable {
    public var mode: WatchRecorderMode
    public var errorMessage: String?
    public var statusNote: String
    public var updatedAt: Date
    public var activeSegmentStartedAt: Date?
    public var pendingSegmentCount: Int
    public var pendingBytes: Int64
    public var segmentsRecordedToday: Int
    public var speechSecondsCapturedToday: TimeInterval
    public var isCharging: Bool
    public var batteryPercent: Int?
    public var isSyncing: Bool
    public var lastSyncDate: Date?
    public var syncStatusMessage: String

    public init(
        mode: WatchRecorderMode,
        errorMessage: String? = nil,
        statusNote: String = "",
        updatedAt: Date = Date(),
        activeSegmentStartedAt: Date? = nil,
        pendingSegmentCount: Int = 0,
        pendingBytes: Int64 = 0,
        segmentsRecordedToday: Int = 0,
        speechSecondsCapturedToday: TimeInterval = 0,
        isCharging: Bool = false,
        batteryPercent: Int? = nil,
        isSyncing: Bool = false,
        lastSyncDate: Date? = nil,
        syncStatusMessage: String = ""
    ) {
        self.mode = mode
        self.errorMessage = errorMessage
        self.statusNote = statusNote
        self.updatedAt = updatedAt
        self.activeSegmentStartedAt = activeSegmentStartedAt
        self.pendingSegmentCount = pendingSegmentCount
        self.pendingBytes = pendingBytes
        self.segmentsRecordedToday = segmentsRecordedToday
        self.speechSecondsCapturedToday = speechSecondsCapturedToday
        self.isCharging = isCharging
        self.batteryPercent = batteryPercent
        self.isSyncing = isSyncing
        self.lastSyncDate = lastSyncDate
        self.syncStatusMessage = syncStatusMessage
    }

    /// True if all meaningful fields (everything except `updatedAt`) match.
    public func materiallyEquals(_ other: WatchStatusSnapshot) -> Bool {
        mode == other.mode
            && errorMessage == other.errorMessage
            && statusNote == other.statusNote
            && activeSegmentStartedAt == other.activeSegmentStartedAt
            && pendingSegmentCount == other.pendingSegmentCount
            && pendingBytes == other.pendingBytes
            && segmentsRecordedToday == other.segmentsRecordedToday
            && Int(speechSecondsCapturedToday.rounded()) == Int(other.speechSecondsCapturedToday.rounded())
            && isCharging == other.isCharging
            && batteryPercent == other.batteryPercent
            && isSyncing == other.isSyncing
            && lastSyncDate == other.lastSyncDate
            && syncStatusMessage == other.syncStatusMessage
    }
}

public enum WatchStatusPublishReason: Sendable {
    case lifecycleTransition
    case chargingChanged
    case syncFinished
    case speechStateChanged
    case segmentSaved
    case periodicHeartbeat
}

/// Battery-preserving rate limiter and deduplicator for Watch -> iPhone `updateApplicationContext` pushes.
/// - Lifecycle transitions (start/stop/low-battery/error/interrupted), charging changes, and completed syncs
///   publish immediately (only when state actually changed).
/// - Rapid `listening <-> recordingConversation` transitions and repeated segment saves are throttled so
///   conversational pauses never cause Bluetooth radio chatter.
/// - Periodic heartbeats piggyback on the existing audio loop at most every 15 minutes and only when
///   meaningful metrics (battery >= 5% or pending clip count) actually changed.
public struct WatchStatusPublishPolicy: Sendable {
    public let speechTransitionMinInterval: TimeInterval
    public let segmentSavedMinInterval: TimeInterval
    public let heartbeatMinInterval: TimeInterval
    public let minBatteryDeltaForHeartbeat: Int

    public private(set) var lastPublishedSnapshot: WatchStatusSnapshot?
    public private(set) var lastPublishedAt: Date?

    public init(
        speechTransitionMinInterval: TimeInterval = 120,
        segmentSavedMinInterval: TimeInterval = 120,
        heartbeatMinInterval: TimeInterval = 900,
        minBatteryDeltaForHeartbeat: Int = 5
    ) {
        self.speechTransitionMinInterval = speechTransitionMinInterval
        self.segmentSavedMinInterval = segmentSavedMinInterval
        self.heartbeatMinInterval = heartbeatMinInterval
        self.minBatteryDeltaForHeartbeat = minBatteryDeltaForHeartbeat
    }

    public func shouldPublish(
        _ snapshot: WatchStatusSnapshot,
        reason: WatchStatusPublishReason,
        now: Date = Date()
    ) -> Bool {
        guard let prev = lastPublishedSnapshot, let lastTime = lastPublishedAt else {
            return true
        }
        guard !snapshot.materiallyEquals(prev) else {
            return false
        }

        let elapsed = max(0, now.timeIntervalSince(lastTime))
        switch reason {
        case .lifecycleTransition, .chargingChanged, .syncFinished:
            return true

        case .speechStateChanged:
            return elapsed >= speechTransitionMinInterval

        case .segmentSaved:
            // Notify immediately when transitioning from 0 -> 1+ queued clips on Watch.
            if prev.pendingSegmentCount == 0 && snapshot.pendingSegmentCount > 0 {
                return true
            }
            return elapsed >= segmentSavedMinInterval

        case .periodicHeartbeat:
            guard elapsed >= heartbeatMinInterval else { return false }
            if snapshot.mode != prev.mode
                || snapshot.isCharging != prev.isCharging
                || snapshot.pendingSegmentCount != prev.pendingSegmentCount {
                return true
            }
            if let curBat = snapshot.batteryPercent, let prevBat = prev.batteryPercent {
                return abs(curBat - prevBat) >= minBatteryDeltaForHeartbeat
            }
            return snapshot.batteryPercent != prev.batteryPercent
        }
    }

    public mutating func recordPublished(_ snapshot: WatchStatusSnapshot, at now: Date = Date()) {
        lastPublishedSnapshot = snapshot
        lastPublishedAt = now
    }
}

public enum DurationFormatting {
    public static func short(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%dh %02dm", h, m)
        } else if m > 0 {
            return String(format: "%dm %02ds", m, s)
        } else {
            return "\(s)s"
        }
    }

    public static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
    }
}
