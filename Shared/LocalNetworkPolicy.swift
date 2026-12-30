import Foundation
import CryptoKit

/// Enforces the zero-cloud privacy invariant:
/// 1. Audio sync destinations MUST be local-network, loopback, mDNS `.local`, or private Tailscale peers.
///    Public internet domains and public IPs are rejected before any socket opens.
/// 2. All persisted audio and transcript files are explicitly excluded from iCloud / system cloud backups.
public enum LocalNetworkPolicy {
    public enum ValidationError: LocalizedError, Equatable {
        case emptyHost
        case nonLocalDestination(String)
        case invalidURL

        public var errorDescription: String? {
            switch self {
            case .emptyHost:
                return "Mac host address is empty."
            case .nonLocalDestination(let host):
                return "Blocked non-local destination '\(host)'. WatchRecorder only syncs over local Wi-Fi or private tailnet—never to cloud servers."
            case .invalidURL:
                return "Invalid local sync URL."
            }
        }
    }

    /// Returns true ONLY if `rawHost` is loopback, link-local / Bonjour `.local`, RFC1918 private LAN,
    /// IPv6 ULA (`fc00::/7`), or private Tailscale (`100.64.0.0/10` / `*.ts.net`).
    public static func isLocalOnlyHost(_ rawHost: String) -> Bool {
        let trimmed = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !trimmed.isEmpty else { return false }

        // Strip IPv6 zone identifier (e.g. fe80::1%en0)
        let host = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed

        if host == "localhost" || host == "::1" {
            return true
        }
        // Single-label LAN hostnames (no dots) are mDNS / local router hostnames
        if !host.contains(".") && !host.contains(":") {
            return isValidHostnameLabel(host)
        }
        // Bonjour / mDNS local network names
        if host.hasSuffix(".local") || host.hasSuffix(".local.") {
            return true
        }
        // Private Tailscale MagicDNS hostnames
        if host.hasSuffix(".ts.net") || host.hasSuffix(".ts.net.") {
            return true
        }
        // IPv4 private / loopback / link-local / CGNAT (Tailscale)
        if let octets = parseIPv4(host) {
            let (a, b) = (octets[0], octets[1])
            if a == 127 { return true }                          // 127.0.0.0/8 loopback
            if a == 10 { return true }                           // 10.0.0.0/8 RFC1918
            if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 RFC1918
            if a == 192 && b == 168 { return true }              // 192.168.0.0/16 RFC1918
            if a == 169 && b == 254 { return true }              // 169.254.0.0/16 link-local
            if a == 100 && (64...127).contains(b) { return true }// 100.64.0.0/10 Tailscale CGNAT
            return false
        }
        // IPv6 link-local (fe80::/10) or unique local (fc00::/7)
        if host.contains(":") {
            if host.hasPrefix("fe8") || host.hasPrefix("fe9") || host.hasPrefix("fea") || host.hasPrefix("feb") {
                return true
            }
            if host.hasPrefix("fc") || host.hasPrefix("fd") {
                return true
            }
            return false
        }

        return false
    }

    public static func makeLocalURL(host: String, port: UInt16, path: String) throws -> URL {
        let cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw ValidationError.emptyHost }
        guard isLocalOnlyHost(cleaned) else {
            throw ValidationError.nonLocalDestination(cleaned)
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        components.port = Int(port)
        components.path = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = components.url else {
            throw ValidationError.invalidURL
        }
        return url
    }

    /// Ensures a directory or file is excluded from iCloud / cloud backups.
    public static func excludeFromBackup(url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func generatePairingToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        // Friendly 24-char uppercase base32-ish / hex grouped token
        let hex = bytes.prefix(12).map { String(format: "%02X", $0) }.joined()
        var grouped: [String] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            grouped.append(String(hex[idx..<next]))
            idx = next
        }
        return grouped.joined(separator: "-")
    }

    private static func parseIPv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var values: [Int] = []
        for p in parts {
            guard let n = Int(p), (0...255).contains(n) else { return nil }
            values.append(n)
        }
        return values
    }

    private static func isValidHostnameLabel(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 63 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
