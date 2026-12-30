import Foundation
import Network
import Darwin

/// Zero-dependency local Wi-Fi HTTP server built on Apple `Network.framework` (`NWListener`).
/// Advertises `_watchrecorder._tcp` over Bonjour so Apple Watch and iPhone discover the Mac
/// automatically while charging on local Wi-Fi. Never binds or connects to any cloud service.
public final class LocalSyncServer: @unchecked Sendable {
    public typealias SegmentIngestHandler = @Sendable (Data, AudioSegmentMetadata) async throws -> SyncProtocol.SegmentUploadReceipt
    public typealias ListConversationsHandler = @Sendable () async -> SyncProtocol.ConversationListResponse
    public typealias GetConversationHandler = @Sendable (UUID) async -> ConversationRecord?
    public typealias SetReviewStatusHandler = @Sendable (UUID, ReviewStatus) async -> ConversationRecord?
    public typealias DeleteConversationHandler = @Sendable (UUID) async -> Bool
    public typealias SegmentAudioHandler = @Sendable (UUID) async -> (data: Data, contentType: String)?

    public private(set) var boundPort: UInt16 = 0
    public private(set) var isRunning: Bool = false
    public var onStateChanged: (@Sendable (Bool, UInt16, String?) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "WatchRecorder.LocalSyncServer", qos: .userInitiated)
    private let lock = NSLock()
    private var pairingToken: String
    private let ingestHandler: SegmentIngestHandler
    private let listConversationsHandler: ListConversationsHandler?
    private let getConversationHandler: GetConversationHandler?
    private let setReviewStatusHandler: SetReviewStatusHandler?
    private let deleteConversationHandler: DeleteConversationHandler?
    private let segmentAudioHandler: SegmentAudioHandler?

    public init(
        pairingToken: String,
        ingestHandler: @escaping SegmentIngestHandler,
        listConversationsHandler: ListConversationsHandler? = nil,
        getConversationHandler: GetConversationHandler? = nil,
        setReviewStatusHandler: SetReviewStatusHandler? = nil,
        deleteConversationHandler: DeleteConversationHandler? = nil,
        segmentAudioHandler: SegmentAudioHandler? = nil
    ) {
        self.pairingToken = pairingToken
        self.ingestHandler = ingestHandler
        self.listConversationsHandler = listConversationsHandler
        self.getConversationHandler = getConversationHandler
        self.setReviewStatusHandler = setReviewStatusHandler
        self.deleteConversationHandler = deleteConversationHandler
        self.segmentAudioHandler = segmentAudioHandler
    }

    public func updatePairingToken(_ token: String) {
        lock.lock()
        pairingToken = token
        lock.unlock()
    }

    public func start(port: UInt16 = SyncProtocol.defaultPort, advertiseBonjour: Bool = true) throws {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: port) {
            nwPort = explicit
        } else {
            nwPort = .any
        }

        let newListener = try NWListener(using: params, on: nwPort)
        if advertiseBonjour {
            let serviceName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            newListener.service = NWListener.Service(name: serviceName, type: SyncProtocol.bonjourServiceType)
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let actualPort = newListener.port?.rawValue ?? port
                self.lock.lock()
                self.boundPort = actualPort
                self.isRunning = true
                self.lock.unlock()
                self.onStateChanged?(true, actualPort, nil)
            case .failed(let error):
                self.lock.lock()
                self.isRunning = false
                self.lock.unlock()
                self.onStateChanged?(false, 0, error.localizedDescription)
            case .cancelled:
                self.lock.lock()
                self.isRunning = false
                self.lock.unlock()
                self.onStateChanged?(false, 0, nil)
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        listener = newListener
        newListener.start(queue: queue)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        isRunning = false
        boundPort = 0
        lock.unlock()
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveLoop(connection: connection, accumulated: Data())
    }

    private func receiveLoop(connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
            }

            switch MinimalHTTPRequest.parse(from: buffer) {
            case .parsed(let request):
                Task {
                    let responseData = await self.route(request)
                    self.sendAndClose(connection: connection, data: responseData)
                }
            case .invalid(let reason):
                let resp = MinimalHTTPResponse.error(status: 400, reason: "Bad Request", message: reason)
                self.sendAndClose(connection: connection, data: resp)
            case .incomplete:
                if error != nil || isComplete {
                    connection.cancel()
                } else {
                    self.receiveLoop(connection: connection, accumulated: buffer)
                }
            }
        }
    }

    private func authorize(_ request: MinimalHTTPRequest) -> Data? {
        let expectedToken: String = {
            lock.lock()
            defer { lock.unlock() }
            return pairingToken
        }()
        let providedToken = request.header(SyncProtocol.tokenHeader) ?? ""
        guard !expectedToken.isEmpty, constantTimeEqual(providedToken, expectedToken) else {
            return MinimalHTTPResponse.error(status: 401, reason: "Unauthorized", message: "Invalid pairing token")
        }
        return nil
    }

    private func route(_ request: MinimalHTTPRequest) async -> Data {
        if request.method == "GET" && request.path == SyncProtocol.healthPath {
            let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let payload = SyncProtocol.HealthResponse(
                hostName: hostName,
                localIPs: Self.localIPv4Addresses()
            )
            let data = (try? SyncProtocol.makeJSONEncoder().encode(payload)) ?? Data("{\"ok\":true}".utf8)
            return MinimalHTTPResponse.json(status: 200, reason: "OK", body: data)
        }

        if request.method == "POST" && request.path == SyncProtocol.uploadSegmentPath {
            if let authError = authorize(request) { return authError }

            guard let metaBase64 = request.header(SyncProtocol.metadataHeader) else {
                return MinimalHTTPResponse.error(status: 400, reason: "Bad Request", message: "Missing metadata header")
            }
            guard !request.body.isEmpty else {
                return MinimalHTTPResponse.error(status: 400, reason: "Bad Request", message: "Empty audio body")
            }

            let metadata: AudioSegmentMetadata
            do {
                metadata = try SyncProtocol.decodeMetadataHeader(metaBase64)
            } catch {
                return MinimalHTTPResponse.error(status: 400, reason: "Bad Request", message: "Malformed metadata: \(error.localizedDescription)")
            }

            let actualSHA = LocalNetworkPolicy.sha256Hex(of: request.body)
            if let expectedSHA = request.header(SyncProtocol.sha256Header)?.lowercased(),
               !expectedSHA.isEmpty,
               expectedSHA != actualSHA.lowercased() {
                return MinimalHTTPResponse.error(status: 422, reason: "Unprocessable Entity", message: "SHA-256 verification failed")
            }

            var verifiedMeta = metadata
            verifiedMeta.sha256 = actualSHA
            verifiedMeta.fileSizeBytes = Int64(request.body.count)

            do {
                let receipt = try await ingestHandler(request.body, verifiedMeta)
                let body = try SyncProtocol.makeJSONEncoder().encode(receipt)
                return MinimalHTTPResponse.json(status: 200, reason: "OK", body: body)
            } catch {
                return MinimalHTTPResponse.error(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
            }
        }

        // GET /api/v1/conversations
        if request.method == "GET" && request.path == SyncProtocol.conversationsPath {
            if let authError = authorize(request) { return authError }
            guard let handler = listConversationsHandler else {
                return MinimalHTTPResponse.error(status: 501, reason: "Not Implemented", message: "Library listing unavailable")
            }
            let payload = await handler()
            do {
                let body = try SyncProtocol.makeJSONEncoder().encode(payload)
                return MinimalHTTPResponse.json(status: 200, reason: "OK", body: body)
            } catch {
                return MinimalHTTPResponse.error(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
            }
        }

        // /api/v1/conversations/<uuid> and /api/v1/conversations/<uuid>/review
        let convPrefix = SyncProtocol.conversationsPath + "/"
        if request.path.hasPrefix(convPrefix) {
            let tail = String(request.path.dropFirst(convPrefix.count))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if parts.count == 1, let id = UUID(uuidString: parts[0]) {
                if request.method == "GET" {
                    if let authError = authorize(request) { return authError }
                    guard let handler = getConversationHandler else {
                        return MinimalHTTPResponse.error(status: 501, reason: "Not Implemented", message: "Conversation lookup unavailable")
                    }
                    guard let record = await handler(id) else {
                        return MinimalHTTPResponse.error(status: 404, reason: "Not Found", message: "Conversation not found")
                    }
                    do {
                        let body = try SyncProtocol.makeJSONEncoder().encode(record)
                        return MinimalHTTPResponse.json(status: 200, reason: "OK", body: body)
                    } catch {
                        return MinimalHTTPResponse.error(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
                    }
                } else if request.method == "DELETE" {
                    if let authError = authorize(request) { return authError }
                    guard let handler = deleteConversationHandler else {
                        return MinimalHTTPResponse.error(status: 501, reason: "Not Implemented", message: "Conversation delete unavailable")
                    }
                    let deleted = await handler(id)
                    guard deleted else {
                        return MinimalHTTPResponse.error(status: 404, reason: "Not Found", message: "Conversation not found")
                    }
                    do {
                        let body = try SyncProtocol.makeJSONEncoder().encode(
                            SyncProtocol.DeleteConversationReceipt(deleted: true, conversationID: id)
                        )
                        return MinimalHTTPResponse.json(status: 200, reason: "OK", body: body)
                    } catch {
                        return MinimalHTTPResponse.error(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
                    }
                }
            } else if parts.count == 2, parts[1] == "review", let id = UUID(uuidString: parts[0]), request.method == "POST" {
                if let authError = authorize(request) { return authError }
                guard let handler = setReviewStatusHandler else {
                    return MinimalHTTPResponse.error(status: 501, reason: "Not Implemented", message: "Review update unavailable")
                }
                let update: SyncProtocol.ReviewUpdateRequest
                do {
                    update = try SyncProtocol.makeJSONDecoder().decode(SyncProtocol.ReviewUpdateRequest.self, from: request.body)
                } catch {
                    return MinimalHTTPResponse.error(status: 400, reason: "Bad Request", message: "Malformed review payload: \(error.localizedDescription)")
                }
                guard let updated = await handler(id, update.reviewStatus) else {
                    return MinimalHTTPResponse.error(status: 404, reason: "Not Found", message: "Conversation not found")
                }
                do {
                    let body = try SyncProtocol.makeJSONEncoder().encode(updated)
                    return MinimalHTTPResponse.json(status: 200, reason: "OK", body: body)
                } catch {
                    return MinimalHTTPResponse.error(status: 500, reason: "Internal Server Error", message: error.localizedDescription)
                }
            }
        }

        // GET /api/v1/segments/<uuid>/audio
        let segPrefix = SyncProtocol.uploadSegmentPath + "/"
        if request.method == "GET" && request.path.hasPrefix(segPrefix) {
            let tail = String(request.path.dropFirst(segPrefix.count))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if parts.count == 2, parts[1] == "audio", let segID = UUID(uuidString: parts[0]) {
                if let authError = authorize(request) { return authError }
                guard let handler = segmentAudioHandler else {
                    return MinimalHTTPResponse.error(status: 501, reason: "Not Implemented", message: "Audio streaming unavailable")
                }
                guard let asset = await handler(segID) else {
                    return MinimalHTTPResponse.error(status: 404, reason: "Not Found", message: "Audio segment not found")
                }
                return MinimalHTTPResponse.binary(status: 200, reason: "OK", contentType: asset.contentType, body: asset.data)
            }
        }

        return MinimalHTTPResponse.error(status: 404, reason: "Not Found", message: "Unknown endpoint")
    }

    private func sendAndClose(connection: NWConnection, data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= (ab[i] ^ bb[i])
        }
        return diff == 0
    }

    /// Returns local non-loopback IPv4 addresses on this Mac (Wi-Fi/Ethernet/Tailscale) for easy display.
    public static func localIPv4Addresses() -> [String] {
        var results: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if !ip.hasPrefix("169.254.") && LocalNetworkPolicy.isLocalOnlyHost(ip) && !results.contains(ip) {
                    results.append(ip)
                }
            }
        }
        return results
    }

    public static func localMDNSHostname() -> String {
        let raw = ProcessInfo.processInfo.hostName
        if raw.hasSuffix(".local") { return raw }
        return "\(raw).local"
    }
}
