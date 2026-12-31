#if os(macOS)
import XCTest
import AVFAudio
@testable import WatchRecorder

final class WatchRecorderEndToEndMacTests: XCTestCase {

    /// Full end-to-end local verification:
    /// 1. Synthesize real spoken English audio with macOS `say` and encode to 16 kHz mono AAC `.m4a` (Watch format).
    /// 2. Run `ConversationVAD` on the real speech PCM to confirm it captures real human speech.
    /// 3. Start `LocalSyncServer` (`NWListener`) on `127.0.0.1` ephemeral port with a pairing token.
    /// 4. Verify bad token fails (HTTP 401), then upload `.m4a` via `LocalSyncClient` and verify SHA-256 receipt.
    /// 5. Run Apple's on-device `SpeechAnalyzer` transcription locally and assert spoken words are recognized.
    /// 6. Verify `keepConversation` and `deleteConversation` (confirming permanent deletion of audio file on disk).
    func testFullLocalPipelineWatchVADToMacSyncTranscriptionAndDelete() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchRecorderE2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 1. Synthesize real spoken English conversation audio locally with `say`.
        let aiffURL = tempRoot.appendingPathComponent("speech.aiff")
        let sayProc = Process()
        sayProc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sayProc.arguments = [
            "-o", aiffURL.path,
            "Good morning. Let us review the Apple Watch battery plan and keep every recording completely local on Mac."
        ]
        try sayProc.run()
        sayProc.waitUntilExit()
        XCTAssertEqual(sayProc.terminationStatus, 0, "macOS `say` should synthesize test speech")

        // Convert to Watch's 16 kHz mono Float32 PCM and encode to Watch's 24 kbps mono AAC `.m4a`.
        let pcm16k = try decodeToMono16kFloat(url: aiffURL)
        XCTAssertGreaterThan(pcm16k.count, 16_000 * 3)

        // 2. Prove ConversationVAD triggers on real synthesized spoken speech.
        let vad = ConversationVAD(sampleRate: 16_000, parameters: VADSensitivity.balanced.parameters)
        _ = vad.process(samples: [Float](repeating: 0.0001, count: 16_000)) // 1s quiet baseline
        let vadEvents = vad.process(samples: pcm16k)
        let triggered = vadEvents.contains {
            if case .beginSegment = $0 { return true }
            return false
        }
        XCTAssertTrue(triggered, "ConversationVAD must detect real spoken speech")

        // Write 16 kHz mono AAC `.m4a` clip just like WatchAudioRecorder does.
        let watchClipURL = tempRoot.appendingPathComponent("watch-clip.m4a")
        try writeWatchAAC(samples: pcm16k, sampleRate: 16_000, bitrate: 24_000, to: watchClipURL)
        let watchAudioSHA = try LocalNetworkPolicy.sha256Hex(ofFileAt: watchClipURL)
        let clipDuration = Double(pcm16k.count) / 16_000.0

        // 3. Spin up isolated Mac store + real NWListener local HTTP server on ephemeral port.
        let libraryRoot = tempRoot.appendingPathComponent("MacLibrary", isDirectory: true)
        let store = await MainActor.run {
            ConversationLibraryStore(rootURL: libraryRoot, autoStartServer: false)
        }
        let token = await MainActor.run { store.settings.pairingToken }

        await MainActor.run {
            store.startSyncServer(portOverride: 0, advertiseBonjour: false)
        }
        defer {
            Task { @MainActor in store.stopSyncServer() }
        }

        // Wait briefly for NWListener to reach .ready and publish its ephemeral port.
        var boundPort: UInt16 = 0
        for _ in 0..<40 {
            boundPort = await MainActor.run { store.serverPort }
            if boundPort != 0 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThan(boundPort, 0, "LocalSyncServer should bind an ephemeral port")

        // 4. Test health check + bad token rejection + real SHA-256 verified upload.
        let client = LocalSyncClient(timeout: 15)
        let health = try await client.checkHealth(host: "127.0.0.1", port: boundPort)
        XCTAssertTrue(health.ok)
        XCTAssertTrue(health.localOnly)

        let startedAt = Date().addingTimeInterval(-clipDuration)
        let segmentMeta = AudioSegmentMetadata(
            startedAt: startedAt,
            endedAt: Date(),
            durationSeconds: clipDuration,
            sampleRate: 16_000,
            bitrateBps: 24_000,
            sha256: watchAudioSHA,
            averageSNRDb: 18,
            speechRatio: 0.85,
            marks: [SegmentMark(offsetSeconds: 2.0, label: "Key point")],
            deviceName: "Apple Watch Test"
        )

        do {
            _ = try await client.uploadSegment(
                audioURL: watchClipURL,
                metadata: segmentMeta,
                host: "127.0.0.1",
                port: boundPort,
                pairingToken: "WRONG-TOKEN"
            )
            XCTFail("Expected HTTP 401 for invalid pairing token")
        } catch {
            // Expected authentication rejection
        }

        let receipt = try await client.uploadSegment(
            audioURL: watchClipURL,
            metadata: segmentMeta,
            host: "127.0.0.1",
            port: boundPort,
            pairingToken: token
        )
        XCTAssertTrue(receipt.accepted)
        XCTAssertEqual(receipt.verifiedSHA256, watchAudioSHA)
        XCTAssertFalse(receipt.duplicate)

        // 5. Wait for local on-device SpeechAnalyzer transcription to finish.
        var finishedConversation: ConversationRecord?
        for _ in 0..<120 {
            let conv = await MainActor.run {
                store.conversations.first(where: { $0.id == receipt.conversationID })
            }
            if let conv, conv.transcriptionState.isFinished {
                finishedConversation = conv
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let conv = try XCTUnwrap(finishedConversation, "Conversation should finish transcribing locally")
        XCTAssertEqual(conv.transcriptionState, .completed, "Expected completed transcription, got: \(conv.transcriptionState)")
        let transcriptLower = conv.fullTranscriptText.lowercased()
        XCTAssertTrue(
            transcriptLower.contains("watch") || transcriptLower.contains("battery") || transcriptLower.contains("local"),
            "Transcript should contain spoken keywords; got: \(conv.fullTranscriptText)"
        )
        XCTAssertEqual(conv.reviewStatus, .unreviewed)
        XCTAssertEqual(conv.allMarks.count, 1)

        // Check stored audio file exists and is excluded from cloud backup.
        let storedAudioURL = await MainActor.run { store.audioURL(for: conv.segments[0]) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedAudioURL.path))
        let backupFlag = try storedAudioURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(backupFlag, true)

        // 6. Test Keep -> Delete permanent cleanup.
        await MainActor.run { store.keepConversation(id: conv.id) }
        let keptStatus = await MainActor.run { store.conversations.first(where: { $0.id == conv.id })?.reviewStatus }
        XCTAssertEqual(keptStatus, .kept)

        await MainActor.run { store.deleteConversation(id: conv.id) }
        let remainingCount = await MainActor.run { store.conversations.count }
        XCTAssertEqual(remainingCount, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: storedAudioURL.path),
            "Deleting a conversation must permanently delete its local audio file"
        )
    }

    func testWhisperLocalAutoDetectsMandarinAndMixedSpeech() async throws {
        guard LocalWhisperDiscovery.isWhisperReady else {
            throw XCTSkip("Local whisper-cli or GGML model not installed on this host")
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchRecorderWhisperZH-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Synthesize a Mandarin + English mixed clip with macOS Tingting voice.
        let aiffURL = tempRoot.appendingPathComponent("zh_mix.aiff")
        let sayProc = Process()
        sayProc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sayProc.arguments = [
            "-v", "Tingting",
            "-o", aiffURL.path,
            "你好，这是一个本地语音测试，我们用 Apple Watch 录音并在 Mac 上本地转写。"
        ]
        try sayProc.run()
        sayProc.waitUntilExit()
        guard sayProc.terminationStatus == 0 else {
            throw XCTSkip("Tingting Chinese TTS voice unavailable on this Mac")
        }

        let pcm16k = try decodeToMono16kFloat(url: aiffURL)
        let m4aURL = tempRoot.appendingPathComponent("zh_mix.m4a")
        try writeWatchAAC(samples: pcm16k, sampleRate: 16_000, bitrate: 24_000, to: m4aURL)

        let seg = AudioSegmentMetadata(
            startedAt: Date().addingTimeInterval(-8),
            endedAt: Date(),
            durationSeconds: Double(pcm16k.count) / 16_000.0
        )
        let service = LocalTranscriptionService()
        let config = LocalTranscriptionConfig(engine: .whisperLocal, languageMode: .autoBilingual)
        let outcome = try await service.transcribeSegment(audioURL: m4aURL, segment: seg, config: config)

        let text = outcome.utterances.map(\.text).joined(separator: " ")
        XCTAssertTrue(
            outcome.detectedLanguageLabel.contains("(zh)"),
            "Expected auto-detected Mandarin (zh), got: \(outcome.detectedLanguageLabel)"
        )
        XCTAssertTrue(
            text.contains("你好") || text.contains("录音") || text.contains("本地"),
            "Expected Mandarin transcript words, got: \(text)"
        )
    }

    func testWhisperJSONParserReassemblesSplitUTF8ChineseBytes() throws {
        // Simulate whisper.cpp splitting the 3-byte UTF-8 character "好" (E5 A5 BD) across two segments.
        var raw = Data("{\"result\":{\"language\":\"zh\"},\"transcription\":[{\"offsets\":{\"from\":0,\"to\":1000},\"text\":\"".utf8)
        raw.append(contentsOf: "你".utf8)
        raw.append(contentsOf: [0xE5, 0xA5]) // incomplete lead of "好"
        raw.append(contentsOf: "\"},{\"offsets\":{\"from\":1000,\"to\":2000},\"text\":\"".utf8)
        raw.append(contentsOf: [0xBD])       // trailing continuation byte of "好"
        raw.append(contentsOf: "世界\"}]}".utf8)

        let seg = AudioSegmentMetadata(startedAt: Date(), endedAt: Date().addingTimeInterval(2), durationSeconds: 2)
        let outcome = try LocalTranscriptionService.parseWhisperJSON(
            raw,
            segment: seg,
            mode: .autoBilingual,
            modelPath: "/tmp/ggml-large-v3-turbo.bin"
        )
        let combined = outcome.utterances.map(\.text).joined()
        XCTAssertEqual(combined, "你好世界")
        XCTAssertEqual(outcome.detectedLanguageLabel, "Whisper large-v3-turbo · auto (zh)")
    }

    func testCompanionReadReviewAudioAndDeleteEndpoints() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchRecorderCompanionAPI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryRoot = tempRoot.appendingPathComponent("MacLibrary", isDirectory: true)
        let store = await MainActor.run {
            ConversationLibraryStore(rootURL: libraryRoot, autoStartServer: false)
        }
        let token = await MainActor.run { store.settings.pairingToken }

        await MainActor.run {
            store.startSyncServer(portOverride: 0, advertiseBonjour: false)
        }
        defer {
            Task { @MainActor in store.stopSyncServer() }
        }

        var boundPort: UInt16 = 0
        for _ in 0..<40 {
            boundPort = await MainActor.run { store.serverPort }
            if boundPort != 0 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThan(boundPort, 0)

        let client = LocalSyncClient(timeout: 15, allowsCellularAccess: true)
        let health = try await client.checkHealth(host: "127.0.0.1", port: boundPort)
        XCTAssertTrue(health.capabilities?.contains("conversations") == true)
        XCTAssertTrue(health.capabilities?.contains("delete") == true)

        // Upload a small valid AAC clip so the Mac store has a real conversation + audio file on disk.
        let speech = (0..<16_000).map { i in Float(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0)) * 0.1 }
        let clipURL = tempRoot.appendingPathComponent("clip.m4a")
        try writeWatchAAC(samples: speech, sampleRate: 16_000, bitrate: 24_000, to: clipURL)
        let clipBytes = try Data(contentsOf: clipURL)
        let clipSHA = LocalNetworkPolicy.sha256Hex(of: clipBytes)
        let segID = UUID()
        let meta = AudioSegmentMetadata(
            id: segID,
            startedAt: Date().addingTimeInterval(-5),
            endedAt: Date(),
            durationSeconds: 1.0,
            sha256: clipSHA,
            marks: [SegmentMark(offsetSeconds: 0.4, label: "Check this")],
            deviceName: "Apple Watch Test"
        )

        let receipt = try await client.uploadSegment(
            audioURL: clipURL,
            metadata: meta,
            host: "127.0.0.1",
            port: boundPort,
            pairingToken: token
        )
        let storedAudioURL = await MainActor.run {
            store.conversations
                .first(where: { $0.id == receipt.conversationID })
                .flatMap { $0.segments.first }
                .map { store.audioURL(for: $0) }
        }
        let audioPath = try XCTUnwrap(storedAudioURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioPath.path))

        // Wait briefly for local transcription task to finish so it doesn't race with delete.
        for _ in 0..<60 {
            let done = await MainActor.run {
                store.conversations.first(where: { $0.id == receipt.conversationID })?.transcriptionState.isFinished ?? true
            }
            if done { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        // 1. Auth rejection on list/audio/delete
        do {
            _ = try await client.fetchConversations(host: "127.0.0.1", port: boundPort, pairingToken: "BAD-TOKEN")
            XCTFail("Expected HTTP 401 on unauthorized conversation list")
        } catch LocalSyncClient.SyncError.httpError(let code, _) {
            XCTAssertEqual(code, 401)
        }

        do {
            _ = try await client.deleteConversation(id: receipt.conversationID, host: "127.0.0.1", port: boundPort, pairingToken: "BAD-TOKEN")
            XCTFail("Expected HTTP 401 on unauthorized delete")
        } catch LocalSyncClient.SyncError.httpError(let code, _) {
            XCTAssertEqual(code, 401)
        }

        // 2. Fetch conversations list & single conversation
        let list = try await client.fetchConversations(host: "127.0.0.1", port: boundPort, pairingToken: token)
        XCTAssertEqual(list.conversations.count, 1)
        XCTAssertEqual(list.conversations[0].id, receipt.conversationID)
        XCTAssertEqual(list.conversations[0].allMarks.count, 1)
        XCTAssertEqual(list.totalAudioBytes, Int64(clipBytes.count))

        let single = try await client.fetchConversation(id: receipt.conversationID, host: "127.0.0.1", port: boundPort, pairingToken: token)
        XCTAssertEqual(single.id, receipt.conversationID)
        XCTAssertEqual(single.reviewStatus, .unreviewed)

        // 3. Fetch segment audio bytes over local HTTP
        let downloadedAudio = try await client.fetchSegmentAudio(segmentID: segID, host: "127.0.0.1", port: boundPort, pairingToken: token)
        XCTAssertEqual(LocalNetworkPolicy.sha256Hex(of: downloadedAudio), clipSHA)

        // 4. Keep & unreview remotely from companion
        let kept = try await client.updateReviewStatus(
            conversationID: receipt.conversationID,
            status: .kept,
            host: "127.0.0.1",
            port: boundPort,
            pairingToken: token
        )
        XCTAssertEqual(kept.reviewStatus, .kept)
        let macStatus = await MainActor.run {
            store.conversations.first(where: { $0.id == receipt.conversationID })?.reviewStatus
        }
        XCTAssertEqual(macStatus, .kept)

        // 5. Permanently delete remotely from companion & verify disk cleanup
        let deleteReceipt = try await client.deleteConversation(
            id: receipt.conversationID,
            host: "127.0.0.1",
            port: boundPort,
            pairingToken: token
        )
        XCTAssertTrue(deleteReceipt.deleted)
        XCTAssertEqual(deleteReceipt.conversationID, receipt.conversationID)

        let remainingOnMac = await MainActor.run { store.conversations.count }
        XCTAssertEqual(remainingOnMac, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: audioPath.path),
            "Companion DELETE must permanently remove the audio file on Mac"
        )

        let afterList = try await client.fetchConversations(host: "127.0.0.1", port: boundPort, pairingToken: token)
        XCTAssertTrue(afterList.conversations.isEmpty)

        // Deleting again returns HTTP 404
        do {
            _ = try await client.deleteConversation(id: receipt.conversationID, host: "127.0.0.1", port: boundPort, pairingToken: token)
            XCTFail("Expected HTTP 404 when deleting already-deleted conversation")
        } catch LocalSyncClient.SyncError.httpError(let code, _) {
            XCTAssertEqual(code, 404)
        }
    }

    func testMacTranscriptionRunsStrictlySeriallyAcrossBurstUploads() async throws {
        final class ConcurrencyTracker: @unchecked Sendable {
            private let lock = NSLock()
            var active = 0
            var maxObserved = 0
            var order: [UUID] = []

            func enter(_ id: UUID) {
                lock.lock()
                active += 1
                maxObserved = max(maxObserved, active)
                order.append(id)
                lock.unlock()
            }

            func leave() {
                lock.lock()
                active -= 1
                lock.unlock()
            }
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchRecorderSerialQueue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let tracker = ConcurrencyTracker()
        let mockService = LocalTranscriptionService { _, segment, _ in
            tracker.enter(segment.id)
            try await Task.sleep(nanoseconds: 120_000_000)
            tracker.leave()
            return TranscriptionOutcome(
                utterances: [
                    TranscriptUtterance(
                        segmentID: segment.id,
                        startOffsetSeconds: 0,
                        endOffsetSeconds: 1,
                        absoluteStart: segment.startedAt,
                        text: "Clip \(segment.id.uuidString.prefix(6))"
                    )
                ],
                detectedLanguageLabel: "MockSerial"
            )
        }

        let store = await MainActor.run {
            ConversationLibraryStore(rootURL: tempRoot, transcriber: mockService, autoStartServer: false)
        }

        // Burst-ingest 4 distinct conversations spaced 20 minutes apart simultaneously.
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var segIDs: [UUID] = []
        for i in 0..<4 {
            let id = UUID()
            segIDs.append(id)
            let started = base.addingTimeInterval(Double(i) * 1200)
            let meta = AudioSegmentMetadata(
                id: id,
                startedAt: started,
                endedAt: started.addingTimeInterval(10),
                durationSeconds: 10
            )
            _ = try await store.ingestUploadedSegment(audioData: Data("fake-audio-\(i)".utf8), metadata: meta)
        }

        // Wait until all 4 conversations complete.
        for _ in 0..<80 {
            let allDone = await MainActor.run {
                store.conversations.count == 4 && store.conversations.allSatisfy { $0.transcriptionState == .completed }
            }
            if allDone { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let completedCount = await MainActor.run {
            store.conversations.filter { $0.transcriptionState == .completed }.count
        }
        XCTAssertEqual(completedCount, 4)
        XCTAssertEqual(tracker.maxObserved, 1, "Mac transcriptions must run strictly serially (max 1 at a time)")
        XCTAssertEqual(tracker.order, segIDs, "Queued conversations should transcribe in FIFO order")
    }

    func testMacIncrementalPerClipSavingDuringMultiSegmentTranscription() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchRecorderIncremental-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var allowSecond = false
            private var secondEntered = false

            func markSecondEntered() {
                lock.lock()
                secondEntered = true
                lock.unlock()
            }
            func isSecondEntered() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return secondEntered
            }
            func openSecond() {
                lock.lock()
                allowSecond = true
                lock.unlock()
            }
            func canFinishSecond() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return allowSecond
            }
        }

        let gate = Gate()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let seg1 = AudioSegmentMetadata(startedAt: base, endedAt: base.addingTimeInterval(10), durationSeconds: 10)
        let seg2 = AudioSegmentMetadata(startedAt: base.addingTimeInterval(20), endedAt: base.addingTimeInterval(30), durationSeconds: 10)

        let mockService = LocalTranscriptionService { _, seg, _ in
            if seg.id == seg2.id {
                gate.markSecondEntered()
                while !gate.canFinishSecond() {
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
            }
            return TranscriptionOutcome(
                utterances: [
                    TranscriptUtterance(
                        segmentID: seg.id,
                        startOffsetSeconds: 0,
                        endOffsetSeconds: 5,
                        absoluteStart: seg.startedAt,
                        text: seg.id == seg1.id ? "First clip text" : "Second clip text"
                    )
                ],
                detectedLanguageLabel: "MockIncremental"
            )
        }

        let store = await MainActor.run {
            ConversationLibraryStore(rootURL: tempRoot, transcriber: mockService, autoStartServer: false)
        }

        let r1 = try await store.ingestUploadedSegment(audioData: Data("clip1".utf8), metadata: seg1)
        let r2 = try await store.ingestUploadedSegment(audioData: Data("clip2".utf8), metadata: seg2)
        XCTAssertEqual(r1.conversationID, r2.conversationID)

        // Wait until clip 1 finished and clip 2 is blocked mid-transcription.
        for _ in 0..<80 {
            if gate.isSecondEntered() { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(gate.isSecondEntered())

        // Verify clip 1's transcript is ALREADY saved in memory AND persisted in library.json while clip 2 is still running!
        let midConv = await MainActor.run { store.conversations.first(where: { $0.id == r1.conversationID }) }
        XCTAssertEqual(midConv?.transcriptionState, .transcribing)
        XCTAssertEqual(midConv?.transcribedSegmentIDs, Set([seg1.id]))
        XCTAssertEqual(midConv?.utterances.map(\.text), ["First clip text"])

        let persistedData = try Data(contentsOf: tempRoot.appendingPathComponent("library.json"))
        let persisted = try SyncProtocol.makeJSONDecoder().decode([ConversationRecord].self, from: persistedData)
        XCTAssertEqual(persisted.first?.utterances.map(\.text), ["First clip text"])

        // Let clip 2 finish and verify full completion.
        gate.openSecond()
        for _ in 0..<80 {
            let done = await MainActor.run {
                store.conversations.first(where: { $0.id == r1.conversationID })?.transcriptionState == .completed
            }
            if done { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let finalConv = await MainActor.run { store.conversations.first(where: { $0.id == r1.conversationID }) }
        XCTAssertEqual(finalConv?.transcriptionState, .completed)
        XCTAssertEqual(finalConv?.utterances.map(\.text), ["First clip text", "Second clip text"])
        XCTAssertEqual(finalConv?.transcribedSegmentIDs, Set([seg1.id, seg2.id]))
    }

    func testDeletingActiveConversationCancelsMacTranscriptionImmediately() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchRecorderCancelDelete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        final class CancelTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var startedFirst = false
            private var cancelledFirst = false

            func markStartedFirst() { lock.lock(); startedFirst = true; lock.unlock() }
            func isStartedFirst() -> Bool { lock.lock(); defer { lock.unlock() }; return startedFirst }
            func markCancelledFirst() { lock.lock(); cancelledFirst = true; lock.unlock() }
            func isCancelledFirst() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelledFirst }
        }

        let tracker = CancelTracker()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let seg1 = AudioSegmentMetadata(startedAt: base, endedAt: base.addingTimeInterval(10), durationSeconds: 10)
        let seg2 = AudioSegmentMetadata(startedAt: base.addingTimeInterval(1200), endedAt: base.addingTimeInterval(1210), durationSeconds: 10)

        let mockService = LocalTranscriptionService { _, seg, _ in
            if seg.id == seg1.id {
                tracker.markStartedFirst()
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch is CancellationError {
                    tracker.markCancelledFirst()
                    throw CancellationError()
                }
            }
            return TranscriptionOutcome(
                utterances: [
                    TranscriptUtterance(
                        segmentID: seg.id,
                        startOffsetSeconds: 0,
                        endOffsetSeconds: 4,
                        absoluteStart: seg.startedAt,
                        text: "Second conversation kept"
                    )
                ],
                detectedLanguageLabel: "MockCancel"
            )
        }

        let store = await MainActor.run {
            ConversationLibraryStore(rootURL: tempRoot, transcriber: mockService, autoStartServer: false)
        }

        let r1 = try await store.ingestUploadedSegment(audioData: Data("conv1-audio".utf8), metadata: seg1)
        let r2 = try await store.ingestUploadedSegment(audioData: Data("conv2-audio".utf8), metadata: seg2)
        let conv1AudioURL = await MainActor.run { store.audioURL(for: seg1) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: conv1AudioURL.path))

        // Wait until conv1 is actively transcribing, then delete it from "iPhone".
        for _ in 0..<80 {
            if tracker.isStartedFirst() { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(tracker.isStartedFirst())

        let deleted = await MainActor.run { store.deleteConversation(id: r1.conversationID, source: "iPhone") }
        XCTAssertTrue(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: conv1AudioURL.path))

        // Wait for cancellation + conv2 completion (must finish far faster than the 10s sleep!).
        for _ in 0..<80 {
            let conv2Done = await MainActor.run {
                store.conversations.first(where: { $0.id == r2.conversationID })?.transcriptionState == .completed
            }
            if tracker.isCancelledFirst() && conv2Done { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertTrue(tracker.isCancelledFirst(), "Deleting an active conversation must immediately cancel its transcription task")
        let remaining = await MainActor.run { store.conversations }
        XCTAssertEqual(remaining.map(\.id), [r2.conversationID])
        XCTAssertEqual(remaining.first?.transcriptionState, .completed)
    }

    // MARK: - Audio Helpers

    private func decodeToMono16kFloat(url: URL) throws -> [Float] {
        let inputFile = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inputFile.processingFormat, to: targetFormat) else {
            throw NSError(domain: "Test", code: 1)
        }

        let inputCapacity = AVAudioFrameCount(inputFile.length)
        let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFile.processingFormat, frameCapacity: inputCapacity)!
        try inputFile.read(into: inputBuffer)

        let ratio = 16_000.0 / inputFile.processingFormat.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio) + 1024)
        let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)!

        var provided = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if let convError { throw convError }
        let ptr = outBuffer.floatChannelData![0]
        return Array(UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
    }

    private func writeWatchAAC(samples: [Float], sampleRate: Double, bitrate: Int, to url: URL) throws {
        let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitrate,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        try file.write(from: buffer)
    }
}
#endif
