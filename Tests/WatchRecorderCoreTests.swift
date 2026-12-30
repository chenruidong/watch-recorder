import XCTest
import AVFAudio
@testable import WatchRecorder

final class WatchRecorderCoreTests: XCTestCase {

    // MARK: - Zero-Cloud Local Network Policy

    func testLocalNetworkPolicyAllowsLocalAndBlocksCloud() {
        let allowed = [
            "localhost",
            "127.0.0.1",
            "::1",
            "my-mac.local",
            "My-Mac.local.",
            "192.168.1.42",
            "10.0.0.15",
            "172.16.0.1",
            "172.31.255.254",
            "169.254.10.20",
            "100.64.0.1",
            "100.64.0.42",
            "my-mac.tail12345.ts.net",
            "fe80::1",
            "fd7a:115c:a1e0::1"
        ]
        for host in allowed {
            XCTAssertTrue(LocalNetworkPolicy.isLocalOnlyHost(host), "Expected local host to be allowed: \(host)")
        }

        let blocked = [
            "",
            "api.example.com",
            "cloud.example.org",
            "sync.example.net",
            "example.com",
            "8.8.8.8",
            "1.1.1.1",
            "172.32.0.1",
            "100.128.0.1",
            "203.0.113.5",
            "2606:4700:4700::1111"
        ]
        for host in blocked {
            XCTAssertFalse(LocalNetworkPolicy.isLocalOnlyHost(host), "Expected cloud/public host to be blocked: \(host)")
        }

        XCTAssertThrowsError(try LocalNetworkPolicy.makeLocalURL(host: "api.example.com", port: 443, path: "/v1/audio"))
    }

    // MARK: - Two-Stage Low-Power Conversation VAD

    func testVADSkipsFFTOnSilence() {
        let vad = ConversationVAD(sampleRate: 16_000, parameters: VADSensitivity.balanced.parameters)
        let silence = [Float](repeating: 0.0001, count: 512)
        let analysis = vad.analyzeFrame(silence)
        XCTAssertFalse(analysis.ranSpectralStage, "Stage 1 should reject silence without running FFT")
        XCTAssertFalse(analysis.isClearSpeech)
    }

    func testVADRejectsWhiteNoiseRumbleAndPureTone() {
        let sr = 16_000.0
        let vad = ConversationVAD(sampleRate: sr, parameters: VADSensitivity.balanced.parameters)

        // Prime noise floor with 0.5s of quiet room tone
        let quiet = [Float](repeating: 0.0002, count: 8000)
        _ = vad.process(samples: quiet)

        // 1. Broadband white noise (rain / sleeve rub / HVAC)
        var rng = SplitMix64(seed: 42)
        let whiteNoise = (0..<32_000).map { _ in Float(rng.nextUnitSigned()) * 0.15 }
        let whiteEvents = vad.process(samples: whiteNoise)
        XCTAssertTrue(whiteEvents.isEmpty, "Broadband white noise should not trigger a conversation recording")

        // 2. Low-frequency wind / footstep rumble (90 Hz)
        let rumble = (0..<32_000).map { i in Float(sin(2.0 * .pi * 90.0 * Double(i) / sr)) * 0.25 }
        let rumbleEvents = vad.process(samples: rumble)
        XCTAssertTrue(rumbleEvents.isEmpty, "Low-frequency rumble should not trigger a conversation recording")

        // 3. Pure single-frequency alarm beep (1500 Hz sine)
        let beep = (0..<32_000).map { i in Float(sin(2.0 * .pi * 1500.0 * Double(i) / sr)) * 0.25 }
        let beepEvents = vad.process(samples: beep)
        XCTAssertTrue(beepEvents.isEmpty, "Pure single-frequency beep should not trigger a conversation recording")
    }

    func testVADTriggersOnSustainedFormantSpeechAndClosesAfterHangover() {
        let sr = 16_000.0
        var params = VADSensitivity.balanced.parameters
        params.hangoverDuration = 1.0
        params.confirmationDuration = 0.6
        params.preRollDuration = 0.5

        let vad = ConversationVAD(sampleRate: sr, parameters: params)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 0.6s quiet baseline
        _ = vad.process(samples: [Float](repeating: 0.0002, count: 9_600), timestamp: t0)
        XCTAssertFalse(vad.isRecording)

        // 2.0s synthetic multi-formant voiced speech (fundamental 150 Hz + speech formants 450, 900, 1350, 2100 Hz)
        let speech = (0..<32_000).map { i -> Float in
            let t = Double(i) / sr
            let syllabicEnv = 0.65 + 0.35 * sin(2.0 * .pi * 4.0 * t)
            let wave = 0.40 * sin(2.0 * .pi * 450.0 * t)
                + 0.35 * sin(2.0 * .pi * 900.0 * t)
                + 0.20 * sin(2.0 * .pi * 1450.0 * t)
                + 0.15 * sin(2.0 * .pi * 2200.0 * t)
            return Float(wave * syllabicEnv * 0.22)
        }
        let speechEvents = vad.process(samples: speech, timestamp: t0.addingTimeInterval(2.0))

        let began = speechEvents.contains {
            if case .beginSegment(let preRoll, _, _) = $0 { return !preRoll.isEmpty }
            return false
        }
        XCTAssertTrue(began, "Sustained formant-rich speech should begin a segment with pre-roll")
        XCTAssertTrue(vad.isRecording)

        // 1.5s silence -> should finalize segment via hangover
        let trailingSilence = [Float](repeating: 0.0002, count: 24_000)
        let endEvents = vad.process(samples: trailingSilence, timestamp: t0.addingTimeInterval(3.5))
        let ended = endEvents.contains {
            if case .endSegment(_, let reason, _, _) = $0 { return reason == .silenceHangover }
            return false
        }
        XCTAssertTrue(ended, "Trailing silence beyond hangover should finalize the segment")
        XCTAssertFalse(vad.isRecording)
    }

    // MARK: - Conversation Organization & Search

    func testConversationOrganizerMergesNearbySegmentsAndSeparatesDistantOnes() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let s1 = AudioSegmentMetadata(startedAt: base, endedAt: base.addingTimeInterval(60), durationSeconds: 60)
        let s2 = AudioSegmentMetadata(startedAt: base.addingTimeInterval(180), endedAt: base.addingTimeInterval(240), durationSeconds: 60) // 2 min gap -> merge
        let s3 = AudioSegmentMetadata(startedAt: base.addingTimeInterval(2000), endedAt: base.addingTimeInterval(2090), durationSeconds: 90) // ~29 min gap -> separate

        var conversations: [ConversationRecord] = []
        let r1 = ConversationOrganizer.ingestSegment(s1, into: &conversations, mergeGapSeconds: 300)
        let r2 = ConversationOrganizer.ingestSegment(s2, into: &conversations, mergeGapSeconds: 300)
        let r3 = ConversationOrganizer.ingestSegment(s3, into: &conversations, mergeGapSeconds: 300)
        let dup = ConversationOrganizer.ingestSegment(s1, into: &conversations, mergeGapSeconds: 300)

        XCTAssertTrue(r1.isNewSegment)
        XCTAssertEqual(r1.conversationID, r2.conversationID)
        XCTAssertNotEqual(r1.conversationID, r3.conversationID)
        XCTAssertFalse(dup.isNewSegment)
        XCTAssertEqual(conversations.count, 2)

        let merged = conversations.first(where: { $0.id == r1.conversationID })
        XCTAssertEqual(merged?.segments.count, 2)
        XCTAssertEqual(merged?.totalAudioDuration, 120)
    }

    func testLocalSegmentStoreExcludesFromBackupAndDeletesCleanly() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("WatchRecorderStoreTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = LocalSegmentStore(rootURL: tmp)
        let payload = Data("fake-aac-audio-bytes".utf8)
        let now = Date()
        let meta = AudioSegmentMetadata(startedAt: now.addingTimeInterval(-10), endedAt: now, durationSeconds: 10)
        try store.saveSegment(audioData: payload, metadata: meta)

        let pending = store.pendingSegments()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.sha256, LocalNetworkPolicy.sha256Hex(of: payload))

        let resourceValues = try store.audioURL(for: meta.id).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        store.removeSegment(id: meta.id)
        XCTAssertTrue(store.pendingSegments().isEmpty)
    }

    func testMinimalHTTPRequestParser() {
        let body = Data([0x01, 0x02, 0x03, 0x04])
        var raw = Data("POST /api/v1/segments HTTP/1.1\r\nHost: mac.local\r\nX-WatchRecorder-Token: ABCD\r\nContent-Length: 4\r\n\r\n".utf8)
        raw.append(body)

        let partial = MinimalHTTPRequest.parse(from: raw.dropLast(2))
        XCTAssertEqual(partial, .incomplete)

        guard case .parsed(let req) = MinimalHTTPRequest.parse(from: raw) else {
            return XCTFail("Expected parsed HTTP request")
        }
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/api/v1/segments")
        XCTAssertEqual(req.header("X-WatchRecorder-Token"), "ABCD")
        XCTAssertEqual(req.body, body)
    }

    func testSyncProtocolConversationEndpointsAndPayloads() throws {
        let convID = UUID()
        let segID = UUID()
        XCTAssertEqual(SyncProtocol.conversationPath(id: convID), "/api/v1/conversations/\(convID.uuidString)")
        XCTAssertEqual(SyncProtocol.conversationReviewPath(id: convID), "/api/v1/conversations/\(convID.uuidString)/review")
        XCTAssertEqual(SyncProtocol.segmentAudioPath(id: segID), "/api/v1/segments/\(segID.uuidString)/audio")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let seg = AudioSegmentMetadata(id: segID, startedAt: now, endedAt: now.addingTimeInterval(30), durationSeconds: 30, fileSizeBytes: 90_000)
        let conv = ConversationRecord(
            id: convID,
            title: "Morning Sync",
            startedAt: now,
            endedAt: now.addingTimeInterval(30),
            reviewStatus: .unreviewed,
            transcriptionState: .completed,
            segments: [seg],
            utterances: [
                TranscriptUtterance(segmentID: segID, startOffsetSeconds: 1.0, endOffsetSeconds: 4.0, absoluteStart: now.addingTimeInterval(1), text: "Hello from Watch")
            ]
        )

        let list = SyncProtocol.ConversationListResponse(conversations: [conv], totalAudioBytes: 90_000, serverHostName: "Mac-mini")
        let encoded = try SyncProtocol.makeJSONEncoder().encode(list)
        let decoded = try SyncProtocol.makeJSONDecoder().decode(SyncProtocol.ConversationListResponse.self, from: encoded)
        XCTAssertEqual(decoded.serverHostName, "Mac-mini")
        XCTAssertEqual(decoded.totalAudioBytes, 90_000)
        XCTAssertEqual(decoded.conversations.count, 1)
        XCTAssertEqual(decoded.conversations[0].fullTranscriptText, "Hello from Watch")

        let deleteReq = Data("DELETE /api/v1/conversations/\(convID.uuidString) HTTP/1.1\r\nHost: mac.local\r\nX-WatchRecorder-Token: TOK\r\n\r\n".utf8)
        guard case .parsed(let parsedDelete) = MinimalHTTPRequest.parse(from: deleteReq) else {
            return XCTFail("Expected parsed DELETE request")
        }
        XCTAssertEqual(parsedDelete.method, "DELETE")
        XCTAssertEqual(parsedDelete.path, "/api/v1/conversations/\(convID.uuidString)")
        XCTAssertEqual(parsedDelete.header("X-WatchRecorder-Token"), "TOK")
    }

    func testWatchStatusSnapshotCodableAndPublishPolicyThrottling() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var policy = WatchStatusPublishPolicy(
            speechTransitionMinInterval: 120,
            segmentSavedMinInterval: 120,
            heartbeatMinInterval: 900,
            minBatteryDeltaForHeartbeat: 5
        )

        let sListening = WatchStatusSnapshot(
            mode: .listening,
            statusNote: "Listening",
            updatedAt: t0,
            pendingSegmentCount: 0,
            pendingBytes: 0,
            batteryPercent: 80,
            syncStatusMessage: "Syncs automatically on charger"
        )

        // Codable round-trip
        let data = try SyncProtocol.makeJSONEncoder().encode(sListening)
        let decoded = try SyncProtocol.makeJSONDecoder().decode(WatchStatusSnapshot.self, from: data)
        XCTAssertEqual(decoded, sListening)

        // First publish always allowed
        XCTAssertTrue(policy.shouldPublish(sListening, reason: .lifecycleTransition, now: t0))
        policy.recordPublished(sListening, at: t0)

        // Identical state (only updatedAt changed) is deduplicated
        var sSame = sListening
        sSame.updatedAt = t0.addingTimeInterval(30)
        XCTAssertTrue(sSame.materiallyEquals(sListening))
        XCTAssertFalse(policy.shouldPublish(sSame, reason: .lifecycleTransition, now: t0.addingTimeInterval(30)))

        // Rapid listening -> recordingConversation within 120s is throttled for battery life
        var sRecording = sListening
        sRecording.mode = .recordingConversation
        sRecording.activeSegmentStartedAt = t0.addingTimeInterval(15)
        XCTAssertFalse(policy.shouldPublish(sRecording, reason: .speechStateChanged, now: t0.addingTimeInterval(15)))

        // Allowed after speechTransitionMinInterval (120s)
        XCTAssertTrue(policy.shouldPublish(sRecording, reason: .speechStateChanged, now: t0.addingTimeInterval(125)))
        policy.recordPublished(sRecording, at: t0.addingTimeInterval(125))

        // First queued clip (0 -> 1) publishes immediately so iPhone shows clip waiting for charger
        var sFirstClip = sRecording
        sFirstClip.mode = .listening
        sFirstClip.activeSegmentStartedAt = nil
        sFirstClip.pendingSegmentCount = 1
        sFirstClip.pendingBytes = 120_000
        XCTAssertTrue(policy.shouldPublish(sFirstClip, reason: .segmentSaved, now: t0.addingTimeInterval(140)))
        policy.recordPublished(sFirstClip, at: t0.addingTimeInterval(140))

        // Second clip shortly after (1 -> 2) is throttled within 120s
        var sSecondClip = sFirstClip
        sSecondClip.pendingSegmentCount = 2
        sSecondClip.pendingBytes = 240_000
        XCTAssertFalse(policy.shouldPublish(sSecondClip, reason: .segmentSaved, now: t0.addingTimeInterval(170)))

        // Lifecycle stop (listening -> idle) always publishes immediately
        var sIdle = sFirstClip
        sIdle.mode = .idle
        sIdle.statusNote = "Stopped"
        XCTAssertTrue(policy.shouldPublish(sIdle, reason: .lifecycleTransition, now: t0.addingTimeInterval(175)))
        policy.recordPublished(sIdle, at: t0.addingTimeInterval(175))

        // Heartbeat suppressed before 900s, and after 900s if battery delta < 5%
        var sBatterySmallDrop = sIdle
        sBatterySmallDrop.batteryPercent = 78
        XCTAssertFalse(policy.shouldPublish(sBatterySmallDrop, reason: .periodicHeartbeat, now: t0.addingTimeInterval(600)))
        XCTAssertFalse(policy.shouldPublish(sBatterySmallDrop, reason: .periodicHeartbeat, now: t0.addingTimeInterval(1200)))

        // Heartbeat allowed after 900s when battery drops >= 5%
        var sBatteryBigDrop = sIdle
        sBatteryBigDrop.batteryPercent = 74
        XCTAssertTrue(policy.shouldPublish(sBatteryBigDrop, reason: .periodicHeartbeat, now: t0.addingTimeInterval(1200)))
    }

    #if os(iOS)
    func testOnDeviceTinyASRParsesTimedSentencesAndRunsNativeSilenceCheck() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let seg = AudioSegmentMetadata(startedAt: now, endedAt: now.addingTimeInterval(2), durationSeconds: 2)

        // Verify JSON word-array assembly honors `join` for CJK and punctuation.
        let jsonEN = #"[{"text":"Good","start":0.0,"end":0.28},{"text":"morning,","start":0.28,"end":0.64},{"text":"Watch!","start":0.7,"end":1.1}]"#
        let parsedEN = try XCTUnwrap(OnDeviceTinyASRService.parseTimedSentenceJSON(jsonEN, segment: seg))
        XCTAssertEqual(parsedEN.text, "Good morning, Watch!")
        XCTAssertEqual(parsedEN.startOffsetSeconds, 0.0, accuracy: 0.01)
        XCTAssertEqual(parsedEN.endOffsetSeconds, 1.1, accuracy: 0.01)

        let jsonZH = #"[{"text":"你","start":0.0,"end":0.2,"join":true},{"text":"好","start":0.2,"end":0.4,"join":true},{"text":"！","start":0.4,"end":0.5,"join":true}]"#
        let parsedZH = try XCTUnwrap(OnDeviceTinyASRService.parseTimedSentenceJSON(jsonZH, segment: seg))
        XCTAssertEqual(parsedZH.text, "你好！")

        // Verify real native TinyASR XCFramework loads bundled models and rejects silence cleanly on iOS Simulator.
        guard OnDeviceTinyASRService.isAvailable else {
            throw XCTSkip("TinyASR XCFramework not bundled in this build")
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("TinyASRTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Write 1.5s of quiet ambient noise as 16 kHz mono WAV inside a scope so AVAudioFile flushes the header.
        let wavURL = tmpDir.appendingPathComponent("silence.wav")
        do {
            let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let wavSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            let file = try AVAudioFile(forWriting: wavURL, settings: wavSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 24_000)!
            buf.frameLength = 24_000
            if let ch = buf.floatChannelData?[0] {
                for i in 0..<24_000 { ch[i] = 0.0001 * sin(Float(i) * 0.01) }
            }
            try file.write(from: buf)
        }

        let service = OnDeviceTinyASRService(cacheDirectory: tmpDir.appendingPathComponent("cache", isDirectory: true))
        let autoOutcome = try await service.transcribeSegment(audioURL: wavURL, segment: seg, languageOverride: .auto, isBackground: true)
        XCTAssertTrue(autoOutcome.utterances.isEmpty, "Silence should produce zero hallucinations")
        XCTAssertFalse(autoOutcome.hasSpeech)
        XCTAssertEqual(autoOutcome.languageLabel, "tinyasr · no speech")

        // Also exercise full native `tinyasr_load_file` + `tinyasr_file_new` + `tinyasr_set_para_file` path on en-ru-uk.tzf
        // in foreground GCD P-core mode and verify progress callback fires to 1.0.
        let progressLock = NSLock()
        var maxProgress = 0.0
        let enOutcome = try await service.transcribeSegment(
            audioURL: wavURL,
            segment: seg,
            languageOverride: .english,
            isBackground: false,
            onProgress: { p in
                progressLock.lock()
                maxProgress = max(maxProgress, p)
                progressLock.unlock()
            }
        )
        XCTAssertTrue(enOutcome.utterances.isEmpty)
        XCTAssertEqual(enOutcome.languageLabel, "tinyasr · en")
        XCTAssertEqual(maxProgress, 1.0, accuracy: 0.001)

        // Verify cooperative cancellation aborts cleanly with CancellationError.
        do {
            _ = try await service.transcribeSegment(
                audioURL: wavURL,
                segment: seg,
                languageOverride: .english,
                isBackground: true,
                shouldStop: { true }
            )
            XCTFail("Expected CancellationError when shouldStop returns true")
        } catch is CancellationError {
            // Expected
        }

        await service.unloadModels()
    }

    func testConversationRecordLegacyDecodingAndSegmentCheckpointing() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let seg1 = AudioSegmentMetadata(startedAt: now, endedAt: now.addingTimeInterval(30), durationSeconds: 30)
        let seg2 = AudioSegmentMetadata(startedAt: now.addingTimeInterval(40), endedAt: now.addingTimeInterval(100), durationSeconds: 60)

        // Legacy completed JSON without `transcribedSegmentIDs` treats existing segments as already transcribed.
        let completed = ConversationRecord(
            title: "Completed",
            startedAt: now,
            endedAt: now.addingTimeInterval(100),
            transcriptionState: .completed,
            segments: [seg1, seg2]
        )
        let encodedCompleted = try SyncProtocol.makeJSONEncoder().encode(completed)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedCompleted) as? [String: Any])
        obj.removeValue(forKey: "transcribedSegmentIDs")
        let legacyCompletedData = try JSONSerialization.data(withJSONObject: obj)
        let decodedCompleted = try SyncProtocol.makeJSONDecoder().decode(ConversationRecord.self, from: legacyCompletedData)
        XCTAssertEqual(decodedCompleted.transcribedSegmentIDs, Set([seg1.id, seg2.id]))
        XCTAssertTrue(decodedCompleted.pendingSegmentsForTranscription.isEmpty)

        // Partial checkpointing tracks remaining duration accurately.
        var partial = ConversationRecord(
            title: "Partial",
            startedAt: now,
            endedAt: now.addingTimeInterval(100),
            transcriptionState: .pending,
            segments: [seg1, seg2],
            transcribedSegmentIDs: [seg1.id]
        )
        XCTAssertEqual(partial.pendingSegmentsForTranscription.map(\.id), [seg2.id])
        XCTAssertEqual(partial.remainingTranscriptionDuration, 60, accuracy: 0.01)
        partial.transcribedSegmentIDs.insert(seg2.id)
        XCTAssertTrue(partial.pendingSegmentsForTranscription.isEmpty)
        XCTAssertEqual(partial.remainingTranscriptionDuration, 0, accuracy: 0.01)
    }
    #endif
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
    mutating func nextUnitSigned() -> Double {
        let u = Double(next() >> 11) / Double(1 << 53)
        return u * 2.0 - 1.0
    }
}
