import Foundation

/// Local-only on-device queue of recorded audio segments (`.m4a` + `.json` sidecar)
/// used on Apple Watch (before nighttime Mac sync) and on iOS Companion (optional local relay).
/// Every stored file is marked `isExcludedFromBackup = true` so it never enters iCloud Backup.
public final class LocalSegmentStore: @unchecked Sendable {
    public let baseDirectory: URL
    private let fm = FileManager.default
    private let lock = NSLock()

    public init(directoryName: String = "WatchRecorderQueue", rootURL: URL? = nil) {
        if let rootURL {
            self.baseDirectory = rootURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.baseDirectory = appSupport.appendingPathComponent(directoryName, isDirectory: true)
        }
        ensureDirectory()
    }

    private func ensureDirectory() {
        if !fm.fileExists(atPath: baseDirectory.path) {
            try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        }
        LocalNetworkPolicy.excludeFromBackup(url: baseDirectory)
    }

    public func audioURL(for id: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(id.uuidString).m4a")
    }

    public func metadataURL(for id: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    /// Saves metadata next to an already-written `.m4a` file and marks both excluded from cloud backup.
    public func saveMetadata(_ metadata: AudioSegmentMetadata) throws {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectory()

        let audioPath = audioURL(for: metadata.id)
        if fm.fileExists(atPath: audioPath.path) {
            LocalNetworkPolicy.excludeFromBackup(url: audioPath)
        }

        let metaURL = metadataURL(for: metadata.id)
        let data = try SyncProtocol.makeJSONEncoder().encode(metadata)
        try data.write(to: metaURL, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: metaURL)
    }

    /// Saves both raw audio data and metadata atomically (used by iOS relay and tests).
    public func saveSegment(audioData: Data, metadata: AudioSegmentMetadata) throws {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectory()

        let audioPath = audioURL(for: metadata.id)
        try audioData.write(to: audioPath, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: audioPath)

        var updated = metadata
        updated.fileSizeBytes = Int64(audioData.count)
        if updated.sha256.isEmpty {
            updated.sha256 = LocalNetworkPolicy.sha256Hex(of: audioData)
        }
        let metaURL = metadataURL(for: metadata.id)
        let data = try SyncProtocol.makeJSONEncoder().encode(updated)
        try data.write(to: metaURL, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: metaURL)
    }

    public func pendingSegments() -> [AudioSegmentMetadata] {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectory()

        guard let files = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = SyncProtocol.makeJSONDecoder()
        var results: [AudioSegmentMetadata] = []
        for url in files where url.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: url),
                  let meta = try? decoder.decode(AudioSegmentMetadata.self, from: data) else {
                continue
            }
            if fm.fileExists(atPath: baseDirectory.appendingPathComponent(meta.fileName).path)
                || fm.fileExists(atPath: audioURL(for: meta.id).path) {
                results.append(meta)
            }
        }
        return results.sorted { $0.startedAt < $1.startedAt }
    }

    public func totalPendingBytes() -> Int64 {
        pendingSegments().reduce(0) { $0 + $1.fileSizeBytes }
    }

    /// Permanently removes both audio and metadata for a segment (called ONLY after verified SHA-256 sync receipt).
    public func removeSegment(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        try? fm.removeItem(at: audioURL(for: id))
        try? fm.removeItem(at: baseDirectory.appendingPathComponent("\(id.uuidString).wav"))
        try? fm.removeItem(at: metadataURL(for: id))
    }

    /// Appends a bounded local-only diagnostic line (kept <= 32 KB, excluded from backups) for troubleshooting.
    public func appendDiagnostic(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectory()
        let logURL = baseDirectory.appendingPathComponent("diagnostics.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "[\(stamp)] \(line)\n"
        var existing = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        existing.append(entry)
        if existing.utf8.count > 32_768 {
            existing = String(existing.suffix(24_000))
        }
        try? existing.write(to: logURL, atomically: true, encoding: .utf8)
        LocalNetworkPolicy.excludeFromBackup(url: logURL)
    }
}

public enum RecorderSettingsStore {
    private static let key = "WatchRecorder.Settings.v1"

    public static func load(defaults: UserDefaults = .standard) -> RecorderSettings {
        guard let data = defaults.data(forKey: key),
              let decoded = try? SyncProtocol.makeJSONDecoder().decode(RecorderSettings.self, from: data) else {
            return RecorderSettings()
        }
        return decoded
    }

    public static func save(_ settings: RecorderSettings, defaults: UserDefaults = .standard) {
        if let data = try? SyncProtocol.makeJSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }
}
