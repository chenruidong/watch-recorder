import Foundation
import Network

/// Represents a Mac running WatchRecorderMac discovered on the local Wi-Fi network via Bonjour.
public struct DiscoveredMacServer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16

    public init(name: String, host: String, port: UInt16) {
        self.id = "\(host):\(port)"
        self.name = name
        self.host = host
        self.port = port
    }
}

/// Discovers WatchRecorderMac peers on local Wi-Fi using Bonjour (`_watchrecorder._tcp`).
public final class LocalMacBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "WatchRecorder.BonjourBrowser", qos: .utility)
    private var resolvedServers: [String: DiscoveredMacServer] = [:]
    private let lock = NSLock()

    public var onServersChanged: (([DiscoveredMacServer]) -> Void)?

    public init() {}

    public func start() {
        stop()
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: SyncProtocol.bonjourServiceType, domain: SyncProtocol.bonjourDomain)
        let newBrowser = NWBrowser(for: descriptor, using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.handleBrowseResults(results)
        }
        browser = newBrowser
        newBrowser.start(queue: queue)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    public func currentServers() -> [DiscoveredMacServer] {
        lock.lock()
        defer { lock.unlock() }
        return Array(resolvedServers.values).sorted { $0.name < $1.name }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        let activeNames = Set(results.compactMap { result -> String? in
            if case .service(let name, _, _, _) = result.endpoint { return name }
            return nil
        })

        lock.lock()
        resolvedServers = resolvedServers.filter { activeNames.contains($0.key) }
        let snapshot = Array(resolvedServers.values).sorted { $0.name < $1.name }
        lock.unlock()
        onServersChanged?(snapshot)

        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            resolveEndpoint(result.endpoint, serviceName: name)
        }
    }

    private func resolveEndpoint(_ endpoint: NWEndpoint, serviceName: String) {
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let remote = connection.currentPath?.remoteEndpoint,
                   case .hostPort(let host, let port) = remote {
                    let hostString = Self.extractHostString(host)
                    if LocalNetworkPolicy.isLocalOnlyHost(hostString) {
                        let server = DiscoveredMacServer(name: serviceName, host: hostString, port: port.rawValue)
                        self?.storeServer(server, key: serviceName)
                    }
                }
                connection.cancel()
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func storeServer(_ server: DiscoveredMacServer, key: String) {
        lock.lock()
        resolvedServers[key] = server
        let snapshot = Array(resolvedServers.values).sorted { $0.name < $1.name }
        lock.unlock()
        onServersChanged?(snapshot)
    }

    private static func extractHostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)"
        case .ipv6(let addr):
            return "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return ""
        }
    }
}

/// Strictly local-network HTTP client used by Apple Watch and iOS Companion to upload audio segments
/// directly to `WatchRecorderMac` with SHA-256 verification before local deletion.
public final class LocalSyncClient: Sendable {
    public enum SyncError: LocalizedError {
        case missingPairingToken
        case httpError(Int, String)
        case sha256Mismatch(expected: String, actual: String)
        case serverRejected

        public var errorDescription: String? {
            switch self {
            case .missingPairingToken:
                return "Pairing token is not configured yet."
            case .httpError(let code, let message):
                return "Mac sync returned HTTP \(code): \(message)"
            case .sha256Mismatch(let expected, let actual):
                return "Checksum mismatch (expected \(expected.prefix(8)), got \(actual.prefix(8))). Keeping Watch copy."
            case .serverRejected:
                return "Mac server rejected segment upload."
            }
        }
    }

    private let session: URLSession

    public init(timeout: TimeInterval = 30, allowsCellularAccess: Bool = false) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(120, timeout * 4)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        // LocalNetworkPolicy always blocks non-local/non-tailnet destinations;
        // allowing cellular on the iPhone companion lets private Tailscale review work away from home Wi-Fi.
        config.allowsCellularAccess = allowsCellularAccess
        self.session = URLSession(configuration: config)
    }

    public func checkHealth(host: String, port: UInt16) async throws -> SyncProtocol.HealthResponse {
        let url = try LocalNetworkPolicy.makeLocalURL(host: host, port: port, path: SyncProtocol.healthPath)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw SyncError.httpError(0, "Invalid response")
        }
        guard http.statusCode == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw SyncError.httpError(http.statusCode, msg)
        }
        return try SyncProtocol.makeJSONDecoder().decode(SyncProtocol.HealthResponse.self, from: data)
    }

    /// Uploads one audio segment over local Wi-Fi and verifies the Mac's SHA-256 receipt.
    public func uploadSegment(
        audioURL: URL,
        metadata: AudioSegmentMetadata,
        host: String,
        port: UInt16,
        pairingToken: String
    ) async throws -> SyncProtocol.SegmentUploadReceipt {
        let token = pairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SyncError.missingPairingToken }

        let url = try LocalNetworkPolicy.makeLocalURL(host: host, port: port, path: SyncProtocol.uploadSegmentPath)
        let audioData = try Data(contentsOf: audioURL)
        let actualSHA = metadata.sha256.isEmpty ? LocalNetworkPolicy.sha256Hex(of: audioData) : metadata.sha256
        var enrichedMeta = metadata
        enrichedMeta.sha256 = actualSHA
        enrichedMeta.fileSizeBytes = Int64(audioData.count)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: SyncProtocol.tokenHeader)
        req.setValue(actualSHA, forHTTPHeaderField: SyncProtocol.sha256Header)
        req.setValue(try SyncProtocol.encodeMetadataHeader(enrichedMeta), forHTTPHeaderField: SyncProtocol.metadataHeader)

        let (data, response) = try await session.upload(for: req, from: audioData)
        guard let http = response as? HTTPURLResponse else {
            throw SyncError.httpError(0, "Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "Upload failed"
            throw SyncError.httpError(http.statusCode, msg)
        }
        let receipt = try SyncProtocol.makeJSONDecoder().decode(SyncProtocol.SegmentUploadReceipt.self, from: data)
        guard receipt.accepted else {
            throw SyncError.serverRejected
        }
        guard receipt.verifiedSHA256.lowercased() == actualSHA.lowercased() else {
            throw SyncError.sha256Mismatch(expected: actualSHA, actual: receipt.verifiedSHA256)
        }
        return receipt
    }

    // MARK: - Mac Transcript Library & Review API (Companion -> Mac over Local Wi-Fi / Tailscale)

    /// Fetches all conversations and their local transcripts from the Mac app.
    public func fetchConversations(
        host: String,
        port: UInt16,
        pairingToken: String
    ) async throws -> SyncProtocol.ConversationListResponse {
        let req = try makeAuthorizedRequest(
            host: host,
            port: port,
            path: SyncProtocol.conversationsPath,
            method: "GET",
            pairingToken: pairingToken
        )
        let data = try await execute(req)
        return try SyncProtocol.makeJSONDecoder().decode(SyncProtocol.ConversationListResponse.self, from: data)
    }

    /// Fetches a single conversation's latest state and transcript from the Mac app.
    public func fetchConversation(
        id: UUID,
        host: String,
        port: UInt16,
        pairingToken: String
    ) async throws -> ConversationRecord {
        let req = try makeAuthorizedRequest(
            host: host,
            port: port,
            path: SyncProtocol.conversationPath(id: id),
            method: "GET",
            pairingToken: pairingToken
        )
        let data = try await execute(req)
        return try SyncProtocol.makeJSONDecoder().decode(ConversationRecord.self, from: data)
    }

    /// Updates a conversation's review status (`kept` or `unreviewed`) on the Mac app.
    public func updateReviewStatus(
        conversationID: UUID,
        status: ReviewStatus,
        host: String,
        port: UInt16,
        pairingToken: String
    ) async throws -> ConversationRecord {
        var req = try makeAuthorizedRequest(
            host: host,
            port: port,
            path: SyncProtocol.conversationReviewPath(id: conversationID),
            method: "POST",
            pairingToken: pairingToken
        )
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try SyncProtocol.makeJSONEncoder().encode(SyncProtocol.ReviewUpdateRequest(reviewStatus: status))
        let data = try await executeUpload(req, body: body)
        return try SyncProtocol.makeJSONDecoder().decode(ConversationRecord.self, from: data)
    }

    /// Permanently deletes a conversation and all of its local audio files on the Mac app.
    public func deleteConversation(
        id: UUID,
        host: String,
        port: UInt16,
        pairingToken: String
    ) async throws -> SyncProtocol.DeleteConversationReceipt {
        let req = try makeAuthorizedRequest(
            host: host,
            port: port,
            path: SyncProtocol.conversationPath(id: id),
            method: "DELETE",
            pairingToken: pairingToken
        )
        let data = try await execute(req)
        return try SyncProtocol.makeJSONDecoder().decode(SyncProtocol.DeleteConversationReceipt.self, from: data)
    }

    /// Downloads one recorded audio segment from the Mac app into memory for local playback during review.
    public func fetchSegmentAudio(
        segmentID: UUID,
        host: String,
        port: UInt16,
        pairingToken: String
    ) async throws -> Data {
        let req = try makeAuthorizedRequest(
            host: host,
            port: port,
            path: SyncProtocol.segmentAudioPath(id: segmentID),
            method: "GET",
            pairingToken: pairingToken
        )
        return try await execute(req)
    }

    private func makeAuthorizedRequest(
        host: String,
        port: UInt16,
        path: String,
        method: String,
        pairingToken: String
    ) throws -> URLRequest {
        let token = pairingToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SyncError.missingPairingToken }
        let url = try LocalNetworkPolicy.makeLocalURL(host: host, port: port, path: path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: SyncProtocol.tokenHeader)
        return req
    }

    private func execute(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: req)
        return try validateHTTPResponse(data: data, response: response)
    }

    private func executeUpload(_ req: URLRequest, body: Data) async throws -> Data {
        let (data, response) = try await session.upload(for: req, from: body)
        return try validateHTTPResponse(data: data, response: response)
    }

    private func validateHTTPResponse(data: Data, response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse else {
            throw SyncError.httpError(0, "Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = Self.extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
            throw SyncError.httpError(http.statusCode, msg)
        }
        return data
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = json["error"] as? String, !err.isEmpty {
            return err
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }
}
