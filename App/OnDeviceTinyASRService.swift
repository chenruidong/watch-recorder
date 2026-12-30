import Foundation
import AVFAudio
import Dispatch
import Darwin
import zlib
#if TINYASR_AVAILABLE
import TinyASR
#endif

public enum PhoneTranscriptionLanguageOverride: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case english
    case mandarin

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (EN / ZH)"
        case .english: return "English"
        case .mandarin: return "Mandarin + Mix"
        }
    }
}

public struct PhoneTranscriptionOutcome: Sendable {
    public let utterances: [TranscriptUtterance]
    public let languageLabel: String
    public let hasSpeech: Bool
    public let detectedModelKey: String?

    public init(
        utterances: [TranscriptUtterance],
        languageLabel: String,
        hasSpeech: Bool = true,
        detectedModelKey: String? = nil
    ) {
        self.utterances = utterances
        self.languageLabel = languageLabel
        self.hasSpeech = hasSpeech
        self.detectedModelKey = detectedModelKey
    }
}

#if TINYASR_AVAILABLE
/// GCD `DispatchQueue.concurrentPerform` (`dispatch_apply_f` with `DISPATCH_APPLY_AUTO`) bridge matching
/// `tinyasr_parallel_for` and `tinylid_parallel_for` (recommended by `tinyasr.h` for Apple Silicon so work runs on Performance cores at caller QoS).
private let tinyASRGCDParallelFor: tinyasr_parallel_for = { _, count, task, ctx in
    guard let task else { return }
    DispatchQueue.concurrentPerform(iterations: count) { i in
        task(ctx, i)
    }
}
#endif

/// 100% offline, on-iPhone speech recognition powered by `tinyasr` (INT4 Zipformer + Silero VAD + tinylid).
///
/// Performance & reliability architecture:
/// - Runs all blocking native C inference on a dedicated serial `DispatchQueue` (never blocks Swift
///   Concurrency's cooperative thread pool), with `.userInitiated` QoS in foreground and `.utility` in background.
/// - Uses `hw.perflevel0.physicalcpu` Performance cores via GCD `dispatch_apply_f` in foreground (avoiding
///   big+little core barrier stalls) and single-threaded mode in background (minimizing Jetsam memory footprint).
/// - Streams audio directly from `AVAudioFile` in 2-second chunks, draining `tinyasr_file_next` incrementally
///   so peak PCM memory stays ~2-3 MiB even for 10+ minute recordings.
/// - Scans language ID in streaming 30-second windows and stops on the first window containing speech.
/// - Checks cooperative stop/expiration flags between chunks so background expiration exits cleanly in <200 ms.
public final class OnDeviceTinyASRService: @unchecked Sendable {
    public enum ServiceError: LocalizedError {
        case libraryUnavailable
        case missingModelAsset(String)
        case decompressionFailed(String)
        case modelLoadFailed(String)
        case audioDecodeFailed(String)
        case transcriptionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .libraryUnavailable:
                return "On-device tinyasr framework is not bundled in this build."
            case .missingModelAsset(let name):
                return "Bundled model asset missing: \(name)"
            case .decompressionFailed(let msg):
                return "Could not unpack on-device model: \(msg)"
            case .modelLoadFailed(let msg):
                return "Could not load tinyasr model: \(msg)"
            case .audioDecodeFailed(let msg):
                return "Could not decode audio for transcription: \(msg)"
            case .transcriptionFailed(let msg):
                return "On-device transcription failed: \(msg)"
            }
        }
    }

    public static var isAvailable: Bool {
        #if TINYASR_AVAILABLE
        return true
        #else
        return false
        #endif
    }

    private let cacheDirectory: URL
    private let workerQueue = DispatchQueue(label: "com.watchrecorder.tinyasr.worker", qos: .userInitiated)

    // Accessed strictly on `workerQueue`.
    #if TINYASR_AVAILABLE
    private var lidHandle: OpaquePointer?
    private var lidThreads: UInt32 = 0
    private var loadedModelKey: String?
    private var modelHandle: OpaquePointer?
    private var modelThreads: UInt32 = 0
    #endif

    public init(cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = appSupport.appendingPathComponent("WatchRecorderTinyASR", isDirectory: true)
        }
    }

    deinit {
        #if TINYASR_AVAILABLE
        let m = modelHandle
        let l = lidHandle
        if let m { tinyasr_free(m) }
        if let l { tinylid_free(l) }
        #endif
    }

    /// Releases native model weights from RAM immediately (called after draining a batch,
    /// on background expiration, or upon receiving `UIApplication.didReceiveMemoryWarningNotification`).
    public func unloadModels() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workerQueue.async {
                self.unloadModelsOnWorkerQueue()
                continuation.resume()
            }
        }
    }

    /// Transcribes one local audio segment on the iPhone using streaming `tinyasr`.
    /// - Parameters:
    ///   - isBackground: Uses 1 thread + `.utility` QoS in background for minimal Jetsam footprint,
    ///     or Performance-core count (`hw.perflevel0.physicalcpu`) via GCD + `.userInitiated` QoS in foreground.
    ///   - beamWidth: Greedy (`1`, default) is 1.4x-2.0x faster with virtually identical triage quality.
    ///   - preferredModelKey: Optional sticky model key (`"en-ru-uk.tzf"` or `"zh.tzf"`) kept on low-confidence LID clips.
    ///   - shouldStop: Checked between streaming chunks; returning `true` aborts cleanly with `CancellationError`.
    ///   - onProgress: Optional `0...1` progress callback invoked periodically during the segment.
    public func transcribeSegment(
        audioURL: URL,
        segment: AudioSegmentMetadata,
        languageOverride: PhoneTranscriptionLanguageOverride = .auto,
        isBackground: Bool = false,
        beamWidth: UInt32 = 1,
        preferredModelKey: String? = nil,
        shouldStop: (@Sendable () -> Bool)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PhoneTranscriptionOutcome {
        #if !TINYASR_AVAILABLE
        throw ServiceError.libraryUnavailable
        #else
        return try await withCheckedThrowingContinuation { continuation in
            let workItem = DispatchWorkItem(qos: isBackground ? .utility : .userInitiated, flags: .enforceQoS) {
                do {
                    let result = try self.transcribeSegmentSync(
                        audioURL: audioURL,
                        segment: segment,
                        languageOverride: languageOverride,
                        isBackground: isBackground,
                        beamWidth: beamWidth,
                        preferredModelKey: preferredModelKey,
                        shouldStop: shouldStop,
                        onProgress: onProgress
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            workerQueue.async(execute: workItem)
        }
        #endif
    }

    // MARK: - Worker-Queue Synchronous Streaming Implementation

    private func unloadModelsOnWorkerQueue() {
        #if TINYASR_AVAILABLE
        var freedAny = false
        if let m = modelHandle {
            tinyasr_free(m)
            modelHandle = nil
            loadedModelKey = nil
            modelThreads = 0
            freedAny = true
        }
        if let l = lidHandle {
            tinylid_free(l)
            lidHandle = nil
            lidThreads = 0
            freedAny = true
        }
        if freedAny {
            malloc_zone_pressure_relief(nil, 0)
        }
        #endif
    }

    #if TINYASR_AVAILABLE
    private func transcribeSegmentSync(
        audioURL: URL,
        segment: AudioSegmentMetadata,
        languageOverride: PhoneTranscriptionLanguageOverride,
        isBackground: Bool,
        beamWidth: UInt32,
        preferredModelKey: String?,
        shouldStop: (@Sendable () -> Bool)?,
        onProgress: (@Sendable (Double) -> Void)?
    ) throws -> PhoneTranscriptionOutcome {
        if shouldStop?() == true { throw CancellationError() }

        let reader = try StreamingPCM16kReader(url: audioURL)
        guard reader.estimatedTotalSamples > 0 else {
            return PhoneTranscriptionOutcome(
                utterances: [],
                languageLabel: "tinyasr · empty",
                hasSpeech: false,
                detectedModelKey: nil
            )
        }

        let vadURL = try ensureUnpackedModel(named: "silero_vad.onnx")
        let parURL = try ensureUnpackedModel(named: "tinypar.tpar")
        let threads: UInt32 = isBackground ? 1 : Self.performanceCoreCount()

        let chosenModelFile: String
        let chosenLangCode: String
        let detectedTag: String
        // When a clip is <= 30s and we ran LID on it, reuse the already-decoded PCM without re-reading disk.
        var cachedWholeClipPCM: [Float]? = nil

        switch languageOverride {
        case .english:
            chosenModelFile = "en-ru-uk.tzf"
            chosenLangCode = "en"
            detectedTag = "en"
        case .mandarin:
            chosenModelFile = "zh.tzf"
            chosenLangCode = "zh-Hans"
            detectedTag = "zh"
        case .auto:
            let lid = try ensureLIDLoaded(vadURL: vadURL, threads: threads)
            let lidWindowSamples = 30 * 16_000 // 30s = 1.92 MiB
            var windowBuf: [Float] = []
            windowBuf.reserveCapacity(min(lidWindowSamples, reader.estimatedTotalSamples + 1024))

            var detected: (lang: String, prob: Float)? = nil
            var windowIndex = 0
            while true {
                if shouldStop?() == true { throw CancellationError() }
                windowBuf.removeAll(keepingCapacity: true)
                let readCount = try reader.readChunk(into: &windowBuf, targetSamples: lidWindowSamples)
                if readCount == 0 { break }
                windowIndex += 1

                let det = detectLanguage(lid: lid, pcm: windowBuf)
                if det.hasSpeech {
                    detected = (det.lang, det.prob)
                    if windowIndex == 1 && reader.reachedEOF {
                        cachedWholeClipPCM = windowBuf
                    }
                    break
                }
                if reader.reachedEOF { break }
            }

            guard let det = detected else {
                onProgress?(1.0)
                return PhoneTranscriptionOutcome(
                    utterances: [],
                    languageLabel: "tinyasr · no speech",
                    hasSpeech: false,
                    detectedModelKey: nil
                )
            }

            let rawModelFile = (det.lang == "zh") ? "zh.tzf" : "en-ru-uk.tzf"
            // Avoid unloading/reloading a 47 MiB model for a noisy clip whose LID confidence is very low.
            if det.prob < 0.35, let sticky = preferredModelKey ?? loadedModelKey,
               (sticky == "zh.tzf" || sticky == "en-ru-uk.tzf") {
                chosenModelFile = sticky
                if sticky == "zh.tzf" {
                    chosenLangCode = "zh-Hans"
                    detectedTag = "auto (zh)"
                } else {
                    chosenLangCode = "en"
                    detectedTag = "auto (en)"
                }
            } else {
                chosenModelFile = rawModelFile
                if rawModelFile == "zh.tzf" {
                    chosenLangCode = "zh-Hans"
                    detectedTag = "auto (zh)"
                } else {
                    chosenLangCode = "en"
                    detectedTag = "auto (en)"
                }
            }
        }

        if shouldStop?() == true { throw CancellationError() }

        let modelURL = try ensureUnpackedModel(named: chosenModelFile)
        let model = try ensureASRModelLoaded(
            key: chosenModelFile,
            modelURL: modelURL,
            vadURL: vadURL,
            parURL: parURL,
            threads: threads
        )

        var errBuf = [CChar](repeating: 0, count: 512)
        guard let fileHandle = chosenLangCode.withCString({ langPtr in
            tinyasr_file_new(model, langPtr, max(1, beamWidth), &errBuf, errBuf.count)
        }) else {
            let msg = String(cString: errBuf)
            throw ServiceError.transcriptionFailed(msg.isEmpty ? "tinyasr_file_new failed" : msg)
        }
        defer { tinyasr_file_free(fileHandle) }

        var rawUtterances: [TranscriptUtterance] = []
        let drainReady = {
            while let cStr = tinyasr_file_next(fileHandle) {
                let jsonStr = String(cString: cStr)
                if let utterance = Self.parseTimedSentenceJSON(jsonStr, segment: segment) {
                    rawUtterances.append(utterance)
                }
            }
        }

        // Feed in 2-second chunks (128 KiB) and drain immediately so tinyasr's sliding window stays <= 3 MiB.
        let chunkSize = 32_000
        let totalEst = max(1, reader.estimatedTotalSamples)
        var samplesPushed = 0
        var lastReportedProgress = -1.0

        let reportProgress = { (done: Int) in
            guard let onProgress else { return }
            let fraction = min(0.99, Double(done) / Double(totalEst))
            if fraction - lastReportedProgress >= 0.05 {
                lastReportedProgress = fraction
                onProgress(fraction)
            }
        }

        if let wholePCM = cachedWholeClipPCM {
            var offset = 0
            while offset < wholePCM.count {
                if shouldStop?() == true { throw CancellationError() }
                let count = min(chunkSize, wholePCM.count - offset)
                wholePCM.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    tinyasr_file_push(fileHandle, base.advanced(by: offset), count)
                }
                drainReady()
                offset += count
                samplesPushed += count
                reportProgress(samplesPushed)
            }
        } else {
            try reader.reset()
            var chunkBuf: [Float] = []
            chunkBuf.reserveCapacity(chunkSize + 4096)
            while true {
                if shouldStop?() == true { throw CancellationError() }
                chunkBuf.removeAll(keepingCapacity: true)
                let readCount = try reader.readChunk(into: &chunkBuf, targetSamples: chunkSize)
                if readCount == 0 { break }
                chunkBuf.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    tinyasr_file_push(fileHandle, base, readCount)
                }
                drainReady()
                samplesPushed += readCount
                reportProgress(samplesPushed)
                if reader.reachedEOF { break }
            }
        }

        if shouldStop?() == true { throw CancellationError() }
        tinyasr_file_finish(fileHandle)
        drainReady()
        onProgress?(1.0)

        return PhoneTranscriptionOutcome(
            utterances: Self.coalesceShortUtterances(rawUtterances),
            languageLabel: "tinyasr · \(detectedTag)",
            hasSpeech: true,
            detectedModelKey: chosenModelFile
        )
    }

    // MARK: - Native Model Lifecycle (One ASR Model Loaded at a Time)

    private static func performanceCoreCount() -> UInt32 {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return UInt32(min(4, count))
        }
        return UInt32(min(2, max(1, ProcessInfo.processInfo.activeProcessorCount)))
    }

    private func configureLIDParallelism(_ lid: OpaquePointer, threads: UInt32) {
        guard lidThreads != threads else { return }
        if threads > 1 {
            tinylid_set_parallel_for(lid, tinyASRGCDParallelFor, nil, threads)
        } else {
            tinylid_set_parallel_for(lid, nil, nil, 1)
        }
        lidThreads = threads
    }

    private func configureASRParallelism(_ model: OpaquePointer, threads: UInt32) {
        guard modelThreads != threads else { return }
        if threads > 1 {
            tinyasr_set_parallel_for(model, tinyASRGCDParallelFor, nil, threads)
        } else {
            tinyasr_set_parallel_for(model, nil, nil, 1)
        }
        modelThreads = threads
    }

    private func ensureLIDLoaded(vadURL: URL, threads: UInt32) throws -> OpaquePointer {
        if let existing = lidHandle {
            configureLIDParallelism(existing, threads: threads)
            return existing
        }
        let lidURL = try ensureUnpackedModel(named: "tinylid.bin")
        let lidData = try Data(contentsOf: lidURL)
        let vadData = try Data(contentsOf: vadURL)

        let handle: OpaquePointer? = lidData.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return tinylid_load(ptr, lidData.count)
        }
        guard let lid = handle else {
            throw ServiceError.modelLoadFailed("tinylid_load returned nil")
        }
        _ = vadData.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
            return tinylid_set_vad(lid, ptr, vadData.count)
        }
        lidThreads = 0
        configureLIDParallelism(lid, threads: threads)
        lidHandle = lid
        return lid
    }

    private func detectLanguage(lid: OpaquePointer, pcm: [Float]) -> (hasSpeech: Bool, lang: String, prob: Float) {
        var langBuf = [CChar](repeating: 0, count: 32)
        var prob: Float = 0
        let rc: Int32 = pcm.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return "en,zh".withCString { cands in
                tinylid_detect(lid, base, buf.count, cands, &langBuf, langBuf.count, &prob)
            }
        }
        guard rc == 1 else {
            return (false, "en", 0)
        }
        let code = String(cString: langBuf).lowercased()
        return (true, code.hasPrefix("zh") ? "zh" : "en", prob)
    }

    private func ensureASRModelLoaded(
        key: String,
        modelURL: URL,
        vadURL: URL,
        parURL: URL,
        threads: UInt32
    ) throws -> OpaquePointer {
        if let existing = modelHandle, loadedModelKey == key {
            configureASRParallelism(existing, threads: threads)
            return existing
        }

        // Release previous language model BEFORE loading the new one to keep peak RAM low.
        if let existing = modelHandle {
            tinyasr_free(existing)
            modelHandle = nil
            loadedModelKey = nil
            modelThreads = 0
            malloc_zone_pressure_relief(nil, 0)
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let loaded = modelURL.path.withCString { asrPath in
            vadURL.path.withCString { vadPath in
                tinyasr_load_file(asrPath, vadPath, &errBuf, errBuf.count)
            }
        }
        guard let model = loaded else {
            let msg = String(cString: errBuf)
            throw ServiceError.modelLoadFailed(msg.isEmpty ? "tinyasr_load_file(\(key)) failed" : msg)
        }

        var parErr = [CChar](repeating: 0, count: 512)
        _ = parURL.path.withCString { parPath in
            tinyasr_set_para_file(model, parPath, &parErr, parErr.count)
        }
        modelThreads = 0
        configureASRParallelism(model, threads: threads)
        modelHandle = model
        loadedModelKey = key
        return model
    }
    #endif

    // MARK: - Streaming Gzip Unpack (64 KB RAM, Excluded From iCloud Backup)

    private func ensureUnpackedModel(named fileName: String) throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheDirectory.path) {
            try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
        LocalNetworkPolicy.excludeFromBackup(url: cacheDirectory)

        let destination = cacheDirectory.appendingPathComponent(fileName)
        if let attrs = try? fm.attributesOfItem(atPath: destination.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > 0 {
            return destination
        }

        let gzName = fileName + ".gz"
        let bundleCandidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("Models").appendingPathComponent(gzName),
            Bundle.main.resourceURL?.appendingPathComponent("TinyASRModels").appendingPathComponent(gzName),
            Bundle.main.resourceURL?.appendingPathComponent(gzName)
        ]
        guard let gzURL = bundleCandidates.compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0.path) }) else {
            throw ServiceError.missingModelAsset(gzName)
        }

        let tmpURL = cacheDirectory.appendingPathComponent("\(fileName).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmpURL) }

        try Self.gunzipFile(from: gzURL, to: tmpURL)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: tmpURL, to: destination)
        LocalNetworkPolicy.excludeFromBackup(url: destination)
        return destination
    }

    static func gunzipFile(from source: URL, to destination: URL) throws {
        guard let gz = source.path.withCString({ gzopen($0, "rb") }) else {
            throw ServiceError.decompressionFailed("Unable to open \(source.lastPathComponent)")
        }
        defer { gzclose(gz) }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destination)
        defer { try? outHandle.close() }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return gzread(gz, base, UInt32(raw.count))
            }
            if bytesRead > 0 {
                try outHandle.write(contentsOf: buffer[0..<Int(bytesRead)])
            } else if bytesRead == 0 {
                break
            } else {
                throw ServiceError.decompressionFailed("gzread failed on \(source.lastPathComponent)")
            }
        }
    }

    // MARK: - Streaming 16 kHz Mono Float Reader (Fast Path + Loop-Safe Converter Fallback)

    final class StreamingPCM16kReader {
        private let url: URL
        private var inputFile: AVAudioFile
        private let isDirect16kMonoFloat: Bool
        private var converter: AVAudioConverter?
        private let targetFormat: AVAudioFormat
        private let ioBuffer: AVAudioPCMBuffer
        private(set) var reachedEOF: Bool = false

        let estimatedTotalSamples: Int

        init(url: URL) throws {
            self.url = url
            do {
                self.inputFile = try AVAudioFile(forReading: url)
            } catch {
                throw ServiceError.audioDecodeFailed(error.localizedDescription)
            }

            let fmt = inputFile.processingFormat
            guard inputFile.length > 0, fmt.sampleRate > 0 else {
                self.isDirect16kMonoFloat = true
                self.targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
                self.ioBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 1024)!
                self.estimatedTotalSamples = 0
                self.reachedEOF = true
                return
            }

            self.estimatedTotalSamples = max(1, Int(Double(inputFile.length) * (16_000.0 / fmt.sampleRate)))
            self.targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

            if fmt.sampleRate == 16_000 && fmt.channelCount == 1 && fmt.commonFormat == .pcmFormatFloat32 && !fmt.isInterleaved {
                self.isDirect16kMonoFloat = true
                self.converter = nil
                guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_768) else {
                    throw ServiceError.audioDecodeFailed("Could not allocate 16 kHz PCM read buffer")
                }
                self.ioBuffer = buf
            } else {
                self.isDirect16kMonoFloat = false
                guard let conv = AVAudioConverter(from: fmt, to: targetFormat),
                      let buf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 32_768) else {
                    throw ServiceError.audioDecodeFailed("Could not initialize 16 kHz mono PCM converter")
                }
                self.converter = conv
                self.ioBuffer = buf
            }
        }

        func reset() throws {
            // Re-opening AVAudioFile guarantees clean AAC packet/priming state from frame 0.
            do {
                self.inputFile = try AVAudioFile(forReading: url)
            } catch {
                throw ServiceError.audioDecodeFailed(error.localizedDescription)
            }
            converter?.reset()
            reachedEOF = (inputFile.length <= 0)
        }

        /// Appends up to `targetSamples` 16 kHz mono float samples into `out` and returns the count appended.
        func readChunk(into out: inout [Float], targetSamples: Int) throws -> Int {
            guard !reachedEOF, targetSamples > 0 else { return 0 }
            let startCount = out.count

            if isDirect16kMonoFloat {
                while out.count - startCount < targetSamples {
                    let remainingInFile = inputFile.length - inputFile.framePosition
                    if remainingInFile <= 0 {
                        reachedEOF = true
                        break
                    }
                    let want = min(Int64(targetSamples - (out.count - startCount)), min(Int64(ioBuffer.frameCapacity), remainingInFile))
                    guard want > 0 else {
                        reachedEOF = true
                        break
                    }
                    ioBuffer.frameLength = 0
                    try inputFile.read(into: ioBuffer, frameCount: AVAudioFrameCount(want))
                    if ioBuffer.frameLength == 0 {
                        reachedEOF = true
                        break
                    }
                    if let ch = ioBuffer.floatChannelData?[0] {
                        out.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(ioBuffer.frameLength)))
                    }
                }
                return out.count - startCount
            }

            guard let converter else {
                reachedEOF = true
                return 0
            }

            var readError: Error?
            var zeroOutputStreak = 0
            while out.count - startCount < targetSamples {
                var convError: NSError?
                var hitInputEOF = false
                let status = converter.convert(to: ioBuffer, error: &convError) { count, outStatus in
                    if self.inputFile.framePosition >= self.inputFile.length {
                        hitInputEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    let frames = AVAudioFrameCount(min(Int64(count), self.inputFile.length - self.inputFile.framePosition))
                    guard frames > 0,
                          let inBuf = AVAudioPCMBuffer(pcmFormat: self.inputFile.processingFormat, frameCapacity: frames) else {
                        hitInputEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    do {
                        try self.inputFile.read(into: inBuf, frameCount: frames)
                        if inBuf.frameLength == 0 {
                            // Guard against AAC priming/length mismatch causing an infinite zero-frame loop.
                            hitInputEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        outStatus.pointee = .haveData
                        return inBuf
                    } catch {
                        readError = error
                        hitInputEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let readError { throw readError }
                if let convError { throw convError }
                if ioBuffer.frameLength > 0, let ch = ioBuffer.floatChannelData?[0] {
                    out.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(ioBuffer.frameLength)))
                    zeroOutputStreak = 0
                } else {
                    zeroOutputStreak += 1
                }
                if status == .endOfStream || status == .inputRanDry || (hitInputEOF && ioBuffer.frameLength == 0) || zeroOutputStreak >= 4 {
                    reachedEOF = true
                    break
                }
                if status == .error {
                    throw ServiceError.audioDecodeFailed("AVAudioConverter error")
                }
            }
            return out.count - startCount
        }
    }

    /// Convenience helper decoding an entire audio file to 16 kHz mono float32 PCM (used by tests).
    static func decodeToMono16kFloat(url: URL) throws -> [Float] {
        let reader = try StreamingPCM16kReader(url: url)
        guard reader.estimatedTotalSamples > 0 else { return [] }
        var samples: [Float] = []
        samples.reserveCapacity(reader.estimatedTotalSamples + 1024)
        while !reader.reachedEOF {
            let n = try reader.readChunk(into: &samples, targetSamples: 32_768)
            if n == 0 { break }
        }
        return samples
    }

    // MARK: - JSON Parsing & Utterance Coalescing

    static func parseTimedSentenceJSON(_ jsonString: String, segment: AudioSegmentMetadata) -> TranscriptUtterance? {
        struct TimedWord: Decodable {
            let text: String
            let start: Double?
            let end: Double?
            let join: Bool?
        }

        guard let data = jsonString.data(using: .utf8),
              let words = try? JSONDecoder().decode([TimedWord].self, from: data),
              !words.isEmpty else {
            return nil
        }

        var assembled = ""
        var minStart: Double?
        var maxEnd: Double?
        for word in words {
            if let s = word.start {
                minStart = minStart.map { min($0, s) } ?? s
            }
            if let e = word.end {
                maxEnd = maxEnd.map { max($0, e) } ?? e
            }
            if word.join == true || assembled.isEmpty || assembled.hasSuffix("\n") {
                assembled += word.text
            } else {
                assembled += " " + word.text
            }
        }

        let cleaned = assembled.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let startSec = max(0, minStart ?? 0)
        let endSec = max(startSec, maxEnd ?? startSec)
        return TranscriptUtterance(
            segmentID: segment.id,
            startOffsetSeconds: startSec,
            endOffsetSeconds: endSec,
            absoluteStart: segment.startedAt.addingTimeInterval(startSec),
            text: cleaned
        )
    }

    static func coalesceShortUtterances(
        _ input: [TranscriptUtterance],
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
                let lastEnded = last.text.last.map { terminalPunctuation.contains($0) } ?? false
                if !lastEnded && gap <= maxGapSeconds && newDuration <= maxMergedDuration {
                    last.text = last.text + " " + item.text
                    last.endOffsetSeconds = max(last.endOffsetSeconds, item.endOffsetSeconds)
                    merged[merged.count - 1] = last
                    continue
                }
            }
            merged.append(item)
        }
        return merged
    }
}
