import Foundation

/// Wire contract for zero-cloud local Wi-Fi transfer between Apple Watch (or iPhone relay) and Mac.
public enum SyncProtocol {
    public static let bonjourServiceType = "_watchrecorder._tcp"
    public static let bonjourDomain = "local."
    public static let defaultPort: UInt16 = 8787
    public static let maxUploadBytes: Int = 64 * 1024 * 1024 // 64 MB cap per 15-min AAC chunk

    public static let tokenHeader = "X-WatchRecorder-Token"
    public static let metadataHeader = "X-WatchRecorder-Metadata"
    public static let sha256Header = "X-WatchRecorder-SHA256"

    public static let healthPath = "/api/v1/health"
    public static let uploadSegmentPath = "/api/v1/segments"
    public static let conversationsPath = "/api/v1/conversations"

    public static func conversationPath(id: UUID) -> String {
        "\(conversationsPath)/\(id.uuidString)"
    }

    public static func conversationReviewPath(id: UUID) -> String {
        "\(conversationsPath)/\(id.uuidString)/review"
    }

    public static func segmentAudioPath(id: UUID) -> String {
        "\(uploadSegmentPath)/\(id.uuidString)/audio"
    }

    public struct HealthResponse: Codable, Equatable, Sendable {
        public let ok: Bool
        public let service: String
        public let hostName: String
        public let localOnly: Bool
        public let version: String
        public let localIPs: [String]?
        public let capabilities: [String]?

        public init(
            ok: Bool = true,
            service: String = "WatchRecorderMac",
            hostName: String,
            localOnly: Bool = true,
            version: String = "1.1.0",
            localIPs: [String]? = nil,
            capabilities: [String]? = ["segments", "conversations", "review", "delete", "audio"]
        ) {
            self.ok = ok
            self.service = service
            self.hostName = hostName
            self.localOnly = localOnly
            self.version = version
            self.localIPs = localIPs
            self.capabilities = capabilities
        }
    }

    public struct ConversationListResponse: Codable, Equatable, Sendable {
        public let conversations: [ConversationRecord]
        public let totalAudioBytes: Int64
        public let serverHostName: String

        public init(
            conversations: [ConversationRecord],
            totalAudioBytes: Int64,
            serverHostName: String
        ) {
            self.conversations = conversations
            self.totalAudioBytes = totalAudioBytes
            self.serverHostName = serverHostName
        }
    }

    public struct ReviewUpdateRequest: Codable, Equatable, Sendable {
        public let reviewStatus: ReviewStatus

        public init(reviewStatus: ReviewStatus) {
            self.reviewStatus = reviewStatus
        }
    }

    public struct DeleteConversationReceipt: Codable, Equatable, Sendable {
        public let deleted: Bool
        public let conversationID: UUID

        public init(deleted: Bool = true, conversationID: UUID) {
            self.deleted = deleted
            self.conversationID = conversationID
        }
    }

    public struct SegmentUploadReceipt: Codable, Equatable, Sendable {
        public let accepted: Bool
        public let segmentID: UUID
        public let verifiedSHA256: String
        public let conversationID: UUID
        public let duplicate: Bool

        public init(
            accepted: Bool,
            segmentID: UUID,
            verifiedSHA256: String,
            conversationID: UUID,
            duplicate: Bool = false
        ) {
            self.accepted = accepted
            self.segmentID = segmentID
            self.verifiedSHA256 = verifiedSHA256
            self.conversationID = conversationID
            self.duplicate = duplicate
        }
    }

    public static func makeJSONEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    public static func makeJSONDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    public static func encodeMetadataHeader(_ metadata: AudioSegmentMetadata) throws -> String {
        let data = try makeJSONEncoder().encode(metadata)
        return data.base64EncodedString()
    }

    public static func decodeMetadataHeader(_ base64: String) throws -> AudioSegmentMetadata {
        guard let data = Data(base64Encoded: base64) else {
            throw NSError(domain: "SyncProtocol", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid base64 metadata header"])
        }
        return try makeJSONDecoder().decode(AudioSegmentMetadata.self, from: data)
    }
}

/// Minimal, zero-dependency HTTP/1.1 request parser and response serializer used by MacApp's `NWListener`.
public struct MinimalHTTPRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let headers: [String: String] // lowercased keys
    public let body: Data

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    public enum ParseResult: Sendable, Equatable {
        case incomplete
        case parsed(MinimalHTTPRequest)
        case invalid(String)
    }

    public static func parse(from buffer: Data, maxBodyBytes: Int = SyncProtocol.maxUploadBytes) -> ParseResult {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerEndRange = buffer.range(of: delimiter) else {
            if buffer.count > 64 * 1024 {
                return .invalid("HTTP headers exceed 64 KB")
            }
            return .incomplete
        }

        let headerData = buffer[..<headerEndRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return .invalid("Non-UTF8 HTTP headers")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .invalid("Empty request line")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .invalid("Malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsedLen = Int(rawLen), parsedLen >= 0 else {
                return .invalid("Invalid Content-Length")
            }
            if parsedLen > maxBodyBytes {
                return .invalid("Payload exceeds max allowed size (\(maxBodyBytes) bytes)")
            }
            contentLength = parsedLen
        } else {
            contentLength = 0
        }

        let bodyStart = headerEndRange.upperBound
        let availableBodyBytes = buffer.count - bodyStart
        guard availableBodyBytes >= contentLength else {
            return .incomplete
        }

        let body = contentLength > 0
            ? Data(buffer[bodyStart..<(bodyStart + contentLength)])
            : Data()
        return .parsed(MinimalHTTPRequest(method: method, path: path, headers: headers, body: body))
    }
}

public enum MinimalHTTPResponse {
    public static func json(status: Int, reason: String, body: Data) -> Data {
        binary(status: status, reason: reason, contentType: "application/json; charset=utf-8", body: body)
    }

    public static func binary(status: Int, reason: String, contentType: String, body: Data) -> Data {
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"
        var data = Data(header.utf8)
        data.append(body)
        return data
    }

    public static func error(status: Int, reason: String, message: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data("{\"error\":\"unknown\"}".utf8)
        return json(status: status, reason: reason, body: payload)
    }
}
