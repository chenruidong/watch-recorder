import Foundation
import AVFAudio
import Speech
import CoreMedia

public enum LocalTranscriptionEngineKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case whisperLocal
    case appleOnDevice

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .whisperLocal: return "Local whisper.cpp (Metal GPU)"
        case .appleOnDevice: return "Apple On-Device Neural Engine (Built-In)"
        }
    }
}

public enum TranscriptionLanguageMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case autoBilingual = "auto"
    case mandarin = "zh"
    case english = "en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoBilingual: return "Auto-Detect (English, Mandarin & Mix)"
        case .mandarin: return "Mandarin / Chinese (with English terms)"
        case .english: return "English"
        }
    }

    public var whisperLanguageArg: String { rawValue }

    public var appleLocaleIdentifier: String {
        switch self {
        case .autoBilingual, .english: return "en_US"
        case .mandarin: return "zh_CN"
        }
    }
}

public struct LocalWhisperDiscovery: Sendable {
    public static let sharedModelsDirectory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("WatchRecorder/models", isDirectory: true)
    }()

    public static func modelSearchDirectories() -> [URL] {
        var dirs: [URL] = []
        if let envDir = ProcessInfo.processInfo.environment["WATCHRECORDER_WHISPER_MODELS_DIR"],
           !envDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            dirs.append(URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true))
        }
        dirs.append(sharedModelsDirectory)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        dirs.append(caches.appendingPathComponent("whisper.cpp", isDirectory: true))
        dirs.append(URL(fileURLWithPath: "/opt/homebrew/share/whisper-cpp", isDirectory: true))
        dirs.append(URL(fileURLWithPath: "/usr/local/share/whisper-cpp", isDirectory: true))
        return dirs
    }

    public static func defaultBinaryPath() -> String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        var candidates: [String] = []
        if let envBin = ProcessInfo.processInfo.environment["WATCHRECORDER_WHISPER_CLI"],
           !envBin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append((envBin as NSString).expandingTildeInPath)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            appSupport.appendingPathComponent("WatchRecorder/bin/whisper-cli").path
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return candidates.first ?? "/opt/homebrew/bin/whisper-cli"
    }

    public static func installedModels() -> [URL] {
        let fm = FileManager.default
        let preferenceOrder = [
            "ggml-large-v3-turbo.bin",
            "ggml-large-v3.bin",
            "ggml-medium.bin",
            "ggml-small.bin",
            "ggml-base.bin",
            "ggml-tiny.bin"
        ]
        var seen = Set<String>()
        var found: [URL] = []
        for dir in modelSearchDirectories() {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
                continue
            }
            for file in files where file.lastPathComponent.hasPrefix("ggml-") && file.pathExtension == "bin" {
                if seen.insert(file.path).inserted {
                    found.append(file)
                }
            }
        }
        return found.sorted { lhs, rhs in
            let li = preferenceOrder.firstIndex(of: lhs.lastPathComponent) ?? 99
            let ri = preferenceOrder.firstIndex(of: rhs.lastPathComponent) ?? 99
            if li != ri { return li < ri }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
    }

    public static func defaultModelPath() -> String {
        if let envModel = ProcessInfo.processInfo.environment["WATCHRECORDER_WHISPER_MODEL"],
           !envModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (envModel as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                return expanded
            }
        }
        if let first = installedModels().first {
            return first.path
        }
        return sharedModelsDirectory.appendingPathComponent("ggml-large-v3-turbo.bin").path
    }

    public static var isWhisperReady: Bool {
        let bin = defaultBinaryPath()
        let model = defaultModelPath()
        return FileManager.default.isExecutableFile(atPath: bin)
            && FileManager.default.fileExists(atPath: model)
    }
}

public struct LocalTranscriptionConfig: Codable, Equatable, Sendable {
    public var engine: LocalTranscriptionEngineKind
    public var languageMode: TranscriptionLanguageMode
    /// Used when `engine == .appleOnDevice` (e.g., `en_US`, `zh_CN`).
    public var localeIdentifier: String
    /// Path to local `whisper-cli` binary (auto-discovered or user-configured in Settings).
    public var cliBinaryPath: String
    /// Path to local GGML Whisper model (auto-discovered or user-configured in Settings).
    public var cliModelPath: String

    public init(
        engine: LocalTranscriptionEngineKind? = nil,
        languageMode: TranscriptionLanguageMode = .autoBilingual,
        localeIdentifier: String = "en_US",
        cliBinaryPath: String? = nil,
        cliModelPath: String? = nil
    ) {
        let resolvedBin = cliBinaryPath ?? LocalWhisperDiscovery.defaultBinaryPath()
        let resolvedModel = cliModelPath ?? LocalWhisperDiscovery.defaultModelPath()
        let whisperAvailable = FileManager.default.isExecutableFile(atPath: resolvedBin)
            && FileManager.default.fileExists(atPath: resolvedModel)
        self.engine = engine ?? (whisperAvailable ? .whisperLocal : .appleOnDevice)
        self.languageMode = languageMode
        self.localeIdentifier = localeIdentifier
        self.cliBinaryPath = resolvedBin
        self.cliModelPath = resolvedModel
    }

    private enum CodingKeys: String, CodingKey {
        case engine, languageMode, localeIdentifier, cliBinaryPath, cliModelPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawEngine = try c.decodeIfPresent(String.self, forKey: .engine)
        let bin = try c.decodeIfPresent(String.self, forKey: .cliBinaryPath)
        let model = try c.decodeIfPresent(String.self, forKey: .cliModelPath)
        let resolvedBin = (bin?.isEmpty == false && FileManager.default.isExecutableFile(atPath: bin!))
            ? bin! : LocalWhisperDiscovery.defaultBinaryPath()
        let resolvedModel = (model?.isEmpty == false && FileManager.default.fileExists(atPath: model!))
            ? model! : LocalWhisperDiscovery.defaultModelPath()

        if rawEngine == "localCLI" || rawEngine == "whisperLocal" {
            self.engine = .whisperLocal
        } else if rawEngine == "appleOnDevice" {
            self.engine = .appleOnDevice
        } else {
            let whisperAvailable = FileManager.default.isExecutableFile(atPath: resolvedBin)
                && FileManager.default.fileExists(atPath: resolvedModel)
            self.engine = whisperAvailable ? .whisperLocal : .appleOnDevice
        }
        self.languageMode = try c.decodeIfPresent(TranscriptionLanguageMode.self, forKey: .languageMode) ?? .autoBilingual
        self.localeIdentifier = try c.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? "en_US"
        self.cliBinaryPath = resolvedBin
        self.cliModelPath = resolvedModel
    }
}

public struct TranscriptionOutcome: Sendable {
    public let utterances: [TranscriptUtterance]
    public let detectedLanguageLabel: String

    public init(utterances: [TranscriptUtterance], detectedLanguageLabel: String) {
        self.utterances = utterances
        self.detectedLanguageLabel = detectedLanguageLabel
    }
}

/// 100% local Mac transcription service (zero cloud audio upload).
///
/// Primary engine (when installed): local `whisper.cpp` (`whisper-cli`, Apple Silicon Metal)
/// with a multilingual GGML model (`ggml-large-v3-turbo.bin` / `ggml-large-v3.bin`) in automatic
/// bilingual mode (English, Mandarin, and mixed Chinese/English code-switching).
/// Built-in fallback: Apple's macOS 26+ on-device `SpeechAnalyzer` / `SpeechTranscriber`.
public actor LocalTranscriptionService {
    public enum TranscriptionError: LocalizedError {
        case unsupportedLocale(String)
        case speechAnalyzerUnavailable
        case audioFileUnreadable(String)
        case cliBinaryMissing(String)
        case cliModelMissing(String)
        case cliFailed(String)

        public var errorDescription: String? {
            switch self {
            case .unsupportedLocale(let id):
                return "Locale '\(id)' is not supported by Apple's on-device SpeechTranscriber."
            case .speechAnalyzerUnavailable:
                return "On-device SpeechTranscriber is unavailable on this macOS version."
            case .audioFileUnreadable(let msg):
                return "Could not open local audio file: \(msg)"
            case .cliBinaryMissing(let path):
                return "Local whisper-cli binary not found at '\(path)'. Install whisper-cpp (e.g. brew install whisper-cpp), configure the path in Settings, or select Apple On-Device."
            case .cliModelMissing(let path):
                return "Local Whisper model not found at '\(path)'."
            case .cliFailed(let msg):
                return "Local Whisper transcription failed: \(msg)"
            }
        }
    }

    public typealias CustomSegmentTranscriber = @Sendable (URL, AudioSegmentMetadata, LocalTranscriptionConfig) async throws -> TranscriptionOutcome

    private let customSegmentTranscriber: CustomSegmentTranscriber?

    public init(customSegmentTranscriber: CustomSegmentTranscriber? = nil) {
        self.customSegmentTranscriber = customSegmentTranscriber
    }

    public func installedLocales() async -> [String] {
        if #available(macOS 26.0, *) {
            let locales = await SpeechTranscriber.installedLocales
            return locales.map(\.identifier).sorted()
        }
        return []
    }

    public func supportedLocales() async -> [String] {
        if #available(macOS 26.0, *) {
            let locales = await SpeechTranscriber.supportedLocales
            return locales.map(\.identifier).sorted()
        }
        return []
    }

    public func ensureLocaleInstalled(_ localeIdentifier: String) async throws {
        guard #available(macOS 26.0, *) else {
            throw TranscriptionError.speechAnalyzerUnavailable
        }
        let requested = Locale(identifier: localeIdentifier)
        guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TranscriptionError.unsupportedLocale(localeIdentifier)
        }
        let transcriber = SpeechTranscriber(locale: resolved, preset: .timeIndexedTranscriptionWithAlternatives)
        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .installed { return }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    /// Transcribes one local audio segment file strictly on this Mac and returns time-indexed utterances
    /// along with the detected/used language label.
    public func transcribeSegment(
        audioURL: URL,
        segment: AudioSegmentMetadata,
        config: LocalTranscriptionConfig
    ) async throws -> TranscriptionOutcome {
        if let customSegmentTranscriber {
            return try await customSegmentTranscriber(audioURL, segment, config)
        }
        switch config.engine {
        case .whisperLocal:
            return try await transcribeWithLocalWhisper(
                audioURL: audioURL,
                segment: segment,
                config: config
            )
        case .appleOnDevice:
            let locale = config.localeIdentifier.isEmpty ? config.languageMode.appleLocaleIdentifier : config.localeIdentifier
            let utterances = try await transcribeWithAppleSpeechAnalyzer(
                audioURL: audioURL,
                segment: segment,
                localeIdentifier: locale
            )
            return TranscriptionOutcome(
                utterances: utterances,
                detectedLanguageLabel: "Apple · \(locale)"
            )
        }
    }

    // MARK: - Local Whisper (whisper.cpp Metal CLI)

    private func transcribeWithLocalWhisper(
        audioURL: URL,
        segment: AudioSegmentMetadata,
        config: LocalTranscriptionConfig
    ) async throws -> TranscriptionOutcome {
        let fm = FileManager.default
        let binaryPath = fm.isExecutableFile(atPath: config.cliBinaryPath)
            ? config.cliBinaryPath
            : LocalWhisperDiscovery.defaultBinaryPath()
        let modelPath = fm.fileExists(atPath: config.cliModelPath)
            ? config.cliModelPath
            : LocalWhisperDiscovery.defaultModelPath()

        guard fm.isExecutableFile(atPath: binaryPath) else {
            throw TranscriptionError.cliBinaryMissing(binaryPath)
        }
        guard !modelPath.isEmpty, fm.fileExists(atPath: modelPath) else {
            throw TranscriptionError.cliModelMissing(modelPath)
        }

        let processBox = CancellableProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let tempDir = fm.temporaryDirectory.appendingPathComponent("WatchRecorder-Whisper-\(UUID().uuidString)", isDirectory: true)
                    defer { try? fm.removeItem(at: tempDir) }

                    do {
                        if processBox.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
                        let wavURL = tempDir.appendingPathComponent("audio.wav")
                        try Self.convertTo16kMonoWAV(source: audioURL, destination: wavURL)

                        if processBox.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }

                        let outPrefix = tempDir.appendingPathComponent("transcript")
                        let threads = String(min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2)))
                        let prompt = Self.prompt(for: config.languageMode)

                        let proc = Process()
                        proc.qualityOfService = .utility
                        proc.executableURL = URL(fileURLWithPath: binaryPath)
                        proc.arguments = [
                            "-m", modelPath,
                            "-f", wavURL.path,
                            "-l", config.languageMode.whisperLanguageArg,
                            "-oj",
                            "-of", outPrefix.path,
                            "-t", threads,
                            "-p", "1",
                            "-mc", "32",
                            "--carry-initial-prompt",
                            "--prompt", prompt
                        ]
                        let stderrPipe = Pipe()
                        proc.standardOutput = FileHandle.nullDevice
                        proc.standardError = stderrPipe

                        guard processBox.attach(proc) else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        defer { processBox.clear() }

                        try proc.run()
                        proc.waitUntilExit()

                        if processBox.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }

                        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        guard proc.terminationStatus == 0 else {
                            let msg = String(data: errData, encoding: .utf8) ?? "Exit \(proc.terminationStatus)"
                            continuation.resume(throwing: TranscriptionError.cliFailed(String(msg.suffix(600))))
                            return
                        }

                        let jsonURL = outPrefix.appendingPathExtension("json")
                        let jsonData = try Data(contentsOf: jsonURL)
                        let parsed = try Self.parseWhisperJSON(jsonData, segment: segment, mode: config.languageMode, modelPath: modelPath)
                        continuation.resume(returning: parsed)
                    } catch {
                        if processBox.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            processBox.cancel()
        }
    }

    private static func prompt(for mode: TranscriptionLanguageMode) -> String {
        switch mode {
        case .autoBilingual:
            return "这是一段中英混合对话。Hello, this is a bilingual Mandarin and English conversation. 嗯，那个，就是，you know."
        case .mandarin:
            return "这是一段普通话对话，可能夹杂英文词汇。请使用简体中文标点。"
        case .english:
            return "Hello, this is a clear English conversation."
        }
    }

    /// Streams any AVFoundation-readable audio (`.m4a`, `.wav`, `.aiff`, `.mp3`, `.caf`)
    /// into a temporary 16 kHz mono 16-bit PCM WAV for `whisper-cli`.
    static func convertTo16kMonoWAV(source: URL, destination: URL) throws {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw TranscriptionError.audioFileUnreadable(error.localizedDescription)
        }
        let duration = Double(input.length) / max(1.0, input.processingFormat.sampleRate)
        guard duration.isFinite, duration > 0 else {
            throw TranscriptionError.audioFileUnreadable("Audio file contains no playable frames.")
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: input.processingFormat, to: targetFormat),
        let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 32_768) else {
            throw TranscriptionError.audioFileUnreadable("Could not initialize 16 kHz mono WAV converter.")
        }

        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let output = try AVAudioFile(
            forWriting: destination,
            settings: wavSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        var readError: Error?
        while true {
            var convError: NSError?
            let state = converter.convert(to: outBuffer, error: &convError) { count, status in
                if input.framePosition >= input.length {
                    status.pointee = .endOfStream
                    return nil
                }
                let frames = AVAudioFrameCount(min(Int64(count), input.length - input.framePosition))
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames) else {
                    status.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: inBuf, frameCount: frames)
                    status.pointee = .haveData
                    return inBuf
                } catch {
                    readError = error
                    status.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let convError { throw convError }
            if outBuffer.frameLength > 0 {
                try output.write(from: outBuffer)
            }
            if state == .endOfStream { break }
            if state == .error {
                throw TranscriptionError.audioFileUnreadable("Audio conversion failed.")
            }
        }
    }

    static func parseWhisperJSON(
        _ data: Data,
        segment: AudioSegmentMetadata,
        mode: TranscriptionLanguageMode,
        modelPath: String
    ) throws -> TranscriptionOutcome {
        struct WhisperJSONRoot: Decodable {
            struct ResultInfo: Decodable {
                let language: String?
            }
            struct Offsets: Decodable {
                let from: Int
                let to: Int
            }
            struct Entry: Decodable {
                let offsets: Offsets?
                let text: String
            }
            let result: ResultInfo?
            let transcription: [Entry]?
        }

        // whisper.cpp can occasionally emit an incomplete/split UTF-8 byte sequence inside a JSON
        // string on CJK/multilingual segments (causing JSONDecoder to throw "data couldn't be read").
        // Preserve any raw >=0x80 bytes as Private-Use scalars (0xE000+byte) through JSON decoding,
        // then reassemble UTF-8 cleanly across adjacent segments.
        let jsonReadyData: Data
        let needsByteReassembly: Bool
        if String(data: data, encoding: .utf8) != nil {
            jsonReadyData = data
            needsByteReassembly = false
        } else {
            var escaped = String()
            escaped.unicodeScalars.reserveCapacity(data.count)
            for byte in data {
                let scalarValue = byte < 128 ? UInt32(byte) : (0xE000 + UInt32(byte))
                if let scalar = UnicodeScalar(scalarValue) {
                    escaped.unicodeScalars.append(scalar)
                }
            }
            jsonReadyData = Data(escaped.utf8)
            needsByteReassembly = true
        }

        let decoded = try JSONDecoder().decode(WhisperJSONRoot.self, from: jsonReadyData)
        let detectedLang = decoded.result?.language ?? mode.rawValue
        let modelLabel = URL(fileURLWithPath: modelPath)
            .deletingPathExtension()
            .lastPathComponent
            .replacingOccurrences(of: "ggml-", with: "")

        var utterances: [TranscriptUtterance] = []
        let ignoredMarkers: Set<String> = ["[BLANK_AUDIO]", "(BLANK_AUDIO)", "[SILENCE]", "[NO_SPEECH]"]

        var carryBytes: [UInt8] = []
        for entry in decoded.transcription ?? [] {
            let decodedText: String
            if needsByteReassembly {
                var rawBytes = carryBytes
                carryBytes.removeAll(keepingCapacity: true)
                for scalar in entry.text.unicodeScalars {
                    if (0xE080...0xE0FF).contains(scalar.value) {
                        rawBytes.append(UInt8(scalar.value - 0xE000))
                    } else {
                        rawBytes.append(contentsOf: scalar.utf8)
                    }
                }
                // If the trailing 1–3 bytes form an incomplete UTF-8 lead sequence, carry them
                // to the next segment so split Chinese characters reassemble cleanly.
                let trailingIncomplete = Self.incompleteTrailingUTF8ByteCount(rawBytes)
                if trailingIncomplete > 0 && trailingIncomplete < rawBytes.count {
                    carryBytes = Array(rawBytes.suffix(trailingIncomplete))
                    rawBytes.removeLast(trailingIncomplete)
                }
                decodedText = String(decoding: rawBytes, as: UTF8.self)
                    .replacingOccurrences(of: "\u{FFFD}", with: "")
            } else {
                decodedText = entry.text
            }

            let cleaned = decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, !ignoredMarkers.contains(cleaned.uppercased()) else { continue }
            let startSec = max(0, Double(entry.offsets?.from ?? 0) / 1000.0)
            let endSec = max(startSec, Double(entry.offsets?.to ?? 0) / 1000.0)
            utterances.append(
                TranscriptUtterance(
                    segmentID: segment.id,
                    startOffsetSeconds: startSec,
                    endOffsetSeconds: endSec,
                    absoluteStart: segment.startedAt.addingTimeInterval(startSec),
                    text: cleaned
                )
            )
        }

        let label: String
        if mode == .autoBilingual {
            label = "Whisper \(modelLabel) · auto (\(detectedLang))"
        } else {
            label = "Whisper \(modelLabel) · \(detectedLang)"
        }
        return TranscriptionOutcome(
            utterances: coalesceShortPhrases(utterances, segment: segment),
            detectedLanguageLabel: label
        )
    }

    private static func incompleteTrailingUTF8ByteCount(_ bytes: [UInt8]) -> Int {
        guard !bytes.isEmpty else { return 0 }
        let checkLimit = min(3, bytes.count)
        for len in 1...checkLimit {
            let startIdx = bytes.count - len
            let lead = bytes[startIdx]
            let expectedLen: Int
            if lead & 0x80 == 0 {
                return 0 // ASCII ends cleanly
            } else if lead & 0xE0 == 0xC0 {
                expectedLen = 2
            } else if lead & 0xF0 == 0xE0 {
                expectedLen = 3
            } else if lead & 0xF8 == 0xF0 {
                expectedLen = 4
            } else {
                continue // continuation byte 0x80..0xBF, keep scanning left for lead byte
            }
            return len < expectedLen ? len : 0
        }
        return 0
    }

    // MARK: - Apple On-Device SpeechAnalyzer (Secondary Fallback)

    private func transcribeWithAppleSpeechAnalyzer(
        audioURL: URL,
        segment: AudioSegmentMetadata,
        localeIdentifier: String
    ) async throws -> [TranscriptUtterance] {
        guard #available(macOS 26.0, *) else {
            throw TranscriptionError.speechAnalyzerUnavailable
        }

        let requestedLocale = Locale(identifier: localeIdentifier)
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
            throw TranscriptionError.unsupportedLocale(localeIdentifier)
        }

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .timeIndexedTranscriptionWithAlternatives
        )

        let status = await AssetInventory.status(forModules: [transcriber])
        if status != .installed {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: audioURL)
        } catch {
            throw TranscriptionError.audioFileUnreadable(error.localizedDescription)
        }

        let analyzer = try await SpeechAnalyzer(
            inputAudioFile: audioFile,
            modules: [transcriber],
            finishAfterFile: true
        )

        var rawUtterances: [TranscriptUtterance] = []
        for try await result in transcriber.results {
            guard result.isFinal else { continue }
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let startSec = max(0, CMTimeGetSeconds(result.range.start))
            let endSec = max(startSec, CMTimeGetSeconds(result.range.end))
            let safeStart = startSec.isFinite ? startSec : 0
            let safeEnd = endSec.isFinite ? endSec : safeStart

            rawUtterances.append(
                TranscriptUtterance(
                    segmentID: segment.id,
                    startOffsetSeconds: safeStart,
                    endOffsetSeconds: safeEnd,
                    absoluteStart: segment.startedAt.addingTimeInterval(safeStart),
                    text: text
                )
            )
        }
        _ = analyzer

        return Self.coalesceShortPhrases(rawUtterances, segment: segment)
    }

    static func coalesceShortPhrases(
        _ input: [TranscriptUtterance],
        segment: AudioSegmentMetadata,
        maxGapSeconds: TimeInterval = 1.2,
        maxMergedDuration: TimeInterval = 18.0
    ) -> [TranscriptUtterance] {
        guard !input.isEmpty else { return [] }
        var merged: [TranscriptUtterance] = []
        let terminalPunctuation: Set<Character> = [".", "!", "?", "。", "！", "？"]

        for item in input {
            if var last = merged.last {
                let gap = item.startOffsetSeconds - last.endOffsetSeconds
                let newDuration = item.endOffsetSeconds - last.startOffsetSeconds
                let lastEndedSentence = last.text.last.map { terminalPunctuation.contains($0) } ?? false

                if !lastEndedSentence && gap <= maxGapSeconds && newDuration <= maxMergedDuration {
                    let separator = Self.needsSpace(between: last.text, and: item.text) ? " " : ""
                    last.text = last.text + separator + item.text
                    last.endOffsetSeconds = max(last.endOffsetSeconds, item.endOffsetSeconds)
                    merged[merged.count - 1] = last
                    continue
                }
            }
            merged.append(item)
        }
        return merged
    }

    private static func needsSpace(between lhs: String, and rhs: String) -> Bool {
        guard let lastScalar = lhs.unicodeScalars.last, let firstScalar = rhs.unicodeScalars.first else {
            return false
        }
        if ",.;:!?)]}，。！？；：".unicodeScalars.contains(firstScalar) { return false }
        let isCJK: (UnicodeScalar) -> Bool = { s in
            (0x4E00...0x9FFF).contains(s.value) || (0x3040...0x30FF).contains(s.value)
        }
        if isCJK(lastScalar) && isCJK(firstScalar) { return false }
        return true
    }
}

/// Thread-safe handle allowing Swift Task cancellation to immediately terminate a running `whisper-cli` Process.
private final class CancellableProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        process = proc
        return true
    }

    func clear() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}
