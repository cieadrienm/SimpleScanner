import Foundation
import Network

public enum BannerProbe {
    public struct ProbeTarget: Equatable, Sendable {
        public let scheme: String
        public let port: Int
    }

    /// Ordered banner probe plan for a host's open ports.
    /// Priority: HTTPS (443, 8443) > HTTP (80, 8080) > SSH (22).
    public static func probePlan(for openPorts: [Int]) -> [ProbeTarget] {
        var plan: [ProbeTarget] = []
        if openPorts.contains(443) { plan.append(ProbeTarget(scheme: "https", port: 443)) }
        if openPorts.contains(8443) { plan.append(ProbeTarget(scheme: "https", port: 8443)) }
        if openPorts.contains(80) { plan.append(ProbeTarget(scheme: "http", port: 80)) }
        if openPorts.contains(8080) { plan.append(ProbeTarget(scheme: "http", port: 8080)) }
        if openPorts.contains(22) { plan.append(ProbeTarget(scheme: "ssh", port: 22)) }
        return plan
    }

    /// Returns a short banner/title for a host based on what's responding on standard ports.
    /// Priority: HTTPS title (443, 8443) > HTTP title (80, 8080) > SSH banner (22).
    public static func fetch(_ ip: String, openPorts: [Int]) async -> String? {
        for target in probePlan(for: openPorts) {
            if Task.isCancelled { return nil }
            switch target.scheme {
            case "https":
                let portArg = target.port == 443 ? nil : target.port
                if let t = await fetchHTTPTitle(ip, scheme: "https", port: portArg) { return t }
            case "http":
                let portArg = target.port == 80 ? nil : target.port
                if let t = await fetchHTTPTitle(ip, scheme: "http", port: portArg) { return t }
            case "ssh":
                if let b = await fetchSSHBanner(ip, port: target.port) { return b }
            default:
                break
            }
        }
        return nil
    }

    // MARK: - HTTP title

    public static let maxHTTPBodyBytes = 64 * 1024

    public static func fetchHTTPTitle(
        _ ip: String,
        scheme: String = "http",
        port: Int? = nil,
        timeout: TimeInterval = 1.5
    ) async -> String? {
        guard let url = URL(string: "\(scheme)://\(ip)\(port.map { ":\($0)" } ?? "")/") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("text/html,*/*;q=0.5", forHTTPHeaderField: "Accept")
        request.setValue("SimpleScanner/1.0", forHTTPHeaderField: "User-Agent")

        let session = httpSession
        do {
            let (bytes, _) = try await session.bytes(for: request)
            var buffer = Data()
            buffer.reserveCapacity(min(8192, maxHTTPBodyBytes))
            for try await byte in bytes {
                if Task.isCancelled { return nil }
                buffer.append(byte)
                if buffer.count >= maxHTTPBodyBytes { break }
                // Early exit once </title> is seen so large pages finish immediately.
                if byte == UInt8(ascii: ">"), buffer.count >= 8,
                   let tail = String(data: buffer.suffix(8), encoding: .ascii),
                   tail.lowercased() == "</title>" {
                    break
                }
            }
            return extractTitle(from: buffer)
        } catch {
            return nil
        }
    }

    private static let httpSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // Trust self-signed certs on local devices via delegate
        return URLSession(configuration: config, delegate: TrustAllDelegate.shared, delegateQueue: nil)
    }()

    /// Extracts and sanitizes `<title>...</title>` from raw HTTP response bytes (UTF-8 with ISO-8859-1 fallback).
    public static func extractTitle(from data: Data) -> String? {
        let slice = data.prefix(maxHTTPBodyBytes)
        let html = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1) ?? ""
        return extractTitle(from: html)
    }

    /// Strips ASCII control characters, collapses whitespace runs, trims, and caps length for UI/export safety.
    public static func sanitizeBanner(_ raw: String, maxLength: Int = 160) -> String? {
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, maxLength))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D || v == 0x20 || v == 0xA0 {
                if !cleaned.isEmpty { pendingSpace = true }
                continue
            }
            if v < 0x20 || v == 0x7F { continue }
            if pendingSpace {
                cleaned.append(" ")
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
            if cleaned.count >= maxLength { break }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func extractTitle(from html: String) -> String? {
        guard let match = html.firstMatch(of: #/<title[^>]*>([\s\S]*?)<\/title>/#.ignoresCase()) else {
            return nil
        }
        let decoded = String(match.1)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        return sanitizeBanner(decoded)
    }

    // MARK: - SSH banner

    public static func fetchSSHBanner(
        _ ip: String,
        port: Int = 22,
        timeoutMs: Int = 1000
    ) async -> String? {
        guard (1...65535).contains(port), !Task.isCancelled,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        let connection = NWConnection(
            to: .hostPort(host: NWEndpoint.Host(ip), port: nwPort),
            using: .tcp
        )
        let queue = DispatchQueue.global(qos: .userInitiated)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let state = ReadState(connection: connection, continuation: continuation)

                connection.stateUpdateHandler = { newState in
                    switch newState {
                    case .ready:
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, _, _ in
                            guard let data, !data.isEmpty,
                                  let line = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                                state.finish(nil)
                                return
                            }
                            let firstLine = line
                                .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                                .first
                                .map(String.init)
                            state.finish(firstLine.flatMap { sanitizeBanner($0) })
                        }
                    case .failed, .cancelled:
                        state.finish(nil)
                    default:
                        break
                    }
                }

                queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                    state.finish(nil)
                }

                if Task.isCancelled { state.finish(nil) }
                else { connection.start(queue: queue) }
            }
        } onCancel: { connection.cancel() }
    }

    private final class ReadState: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let connection: NWConnection
        private let continuation: CheckedContinuation<String?, Never>

        init(connection: NWConnection, continuation: CheckedContinuation<String?, Never>) {
            self.connection = connection
            self.continuation = continuation
        }

        func finish(_ value: String?) {
            lock.lock()
            defer { lock.unlock() }
            guard !done else { return }
            done = true
            connection.cancel()
            continuation.resume(returning: value)
        }
    }
}

// Trust self-signed certs only for hosts in private/local IP ranges (RFC1918 + loopback + link-local).
// Public hosts use default validation so we don't accidentally MITM real internet services.
private final class TrustAllDelegate: NSObject, URLSessionDelegate {
    static let shared = TrustAllDelegate()

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           Self.isLocalIP(host),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    private static func isLocalIP(_ host: String) -> Bool { IPv4.isPrivate(host) }
}
