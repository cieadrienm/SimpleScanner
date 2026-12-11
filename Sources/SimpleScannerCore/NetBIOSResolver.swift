@preconcurrency import Dispatch
import Foundation
import Network

/// NetBIOS Name Service (RFC 1002) resolver.
/// Sends a wildcard NBSTAT query to UDP 137 and parses the node-status response,
/// extracting the Windows-style computer name and workgroup / domain.
///
/// Useful on enterprise networks where DNS records lag and `/usr/sbin/arp` plus
/// the OUI registry are not enough to identify a Windows host.
public enum NetBIOSResolver {
    public struct Result: Sendable, Equatable {
        public let computerName: String?
        public let workgroup: String?
        public init(computerName: String?, workgroup: String?) {
            self.computerName = computerName
            self.workgroup = workgroup
        }
    }

    public static let timeoutMs = 800

    public static func resolve(_ ip: String) async -> Result? {
        guard !Task.isCancelled else { return nil }
        guard let port = NWEndpoint.Port(rawValue: 137) else { return nil }
        let queue = DispatchQueue.global(qos: .userInitiated)
        let host = NWEndpoint.Host(ip)
        let connection = NWConnection(host: host, port: port, using: .udp)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result?, Never>) in
                let state = ResumeOnce()
                let query = buildQuery(transactionID: UInt16.random(in: 0...UInt16.max))

                let timeoutWork = DispatchWorkItem {
                    connection.cancel()
                    state.fire { continuation.resume(returning: nil) }
                }
                queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs), execute: timeoutWork)

                connection.stateUpdateHandler = { newState in
                    switch newState {
                    case .ready:
                        connection.send(content: query, completion: .contentProcessed { _ in })
                        connection.receiveMessage { data, _, _, _ in
                            timeoutWork.cancel()
                            let parsed: Result? = data.flatMap { parseResponse($0) }
                            connection.cancel()
                            state.fire { continuation.resume(returning: parsed) }
                        }
                    case .failed, .cancelled:
                        timeoutWork.cancel()
                        state.fire { continuation.resume(returning: nil) }
                    default:
                        break
                    }
                }
                if Task.isCancelled {
                    timeoutWork.cancel()
                    connection.cancel()
                    state.fire { continuation.resume(returning: nil) }
                } else {
                    connection.start(queue: queue)
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    // MARK: - Wire format

    /// Builds an NBSTAT query packet (50 bytes) for the wildcard name `*`.
    public static func buildQuery(transactionID: UInt16) -> Data {
        var data = Data()
        data.append(UInt8(transactionID >> 8))
        data.append(UInt8(transactionID & 0xFF))
        data.append(contentsOf: [0x00, 0x00])  // Flags: standard query, not recursive
        data.append(contentsOf: [0x00, 0x01])  // QDCOUNT = 1
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // ANCOUNT, NSCOUNT, ARCOUNT = 0

        // Encoded wildcard "*" name. RFC 1002 nibble encoding: each input byte X
        // becomes two bytes (high_nibble + 'A', low_nibble + 'A'). The wildcard
        // is "*" followed by 15 NUL bytes.
        data.append(0x20)  // length of the encoded name (32 bytes)
        let wildcardEncoded = "CK" + String(repeating: "AA", count: 15)
        data.append(contentsOf: Array(wildcardEncoded.utf8))
        data.append(0x00)  // null root terminator

        data.append(contentsOf: [0x00, 0x21])  // QTYPE = NBSTAT (33)
        data.append(contentsOf: [0x00, 0x01])  // QCLASS = IN
        return data
    }

    /// Parses an NBSTAT response. Returns nil for malformed packets.
    public static func parseResponse(_ data: Data) -> Result? {
        guard data.count >= 12 else { return nil }

        let bytes = Array(data)
        var i = 12  // skip the 12-byte header

        // Real Windows/Samba NODE STATUS RESPONSEs typically have QDCOUNT = 0 (the
        // question isn't echoed back) even though our own query sets QDCOUNT = 1 —
        // only skip a question section if the response actually says it has one.
        let qdCount = Int(bytes[4]) << 8 | Int(bytes[5])
        let anCount = Int(bytes[6]) << 8 | Int(bytes[7])
        guard anCount >= 1 else { return nil }
        for _ in 0..<qdCount {
            guard skipName(in: bytes, from: &i) else { return nil }
            guard i + 4 <= bytes.count else { return nil }
            i += 4  // QTYPE + QCLASS
        }

        // Answer record begins. Skip its name.
        guard skipName(in: bytes, from: &i) else { return nil }
        // TYPE(2) + CLASS(2) + TTL(4) + RDLENGTH(2)
        guard i + 10 <= bytes.count else { return nil }
        let answerType = UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
        guard answerType == 0x0021 else { return nil } // NBSTAT
        let rdLength = Int(bytes[i + 8]) << 8 | Int(bytes[i + 9])
        i += 10

        let rdataEnd = i + rdLength
        guard rdLength >= 1, rdataEnd <= bytes.count else { return nil }

        // NBSTAT RDATA: 1 byte name count, then per-name records (18 bytes each).
        let numNames = Int(bytes[i]); i += 1
        guard i + numNames * 18 <= rdataEnd else { return nil }

        var computerName: String?
        var workgroup: String?

        for _ in 0..<numNames {
            guard i + 18 <= rdataEnd else { return nil }
            let nameSlice = Array(bytes[i..<(i + 15)])
            let typeByte = bytes[i + 15]
            let flagsHi  = bytes[i + 16]
            let isGroup  = (flagsHi & 0x80) != 0
            i += 18

            // Keep only printable ASCII (0x20...0x7E) so control characters (\r, \n, \t, \0, BEL) never leak into names.
            let printableBytes = nameSlice.filter { $0 >= 0x20 && $0 < 0x7F }
            let name = (String(bytes: printableBytes, encoding: .ascii) ?? "")
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }

            switch typeByte {
            case 0x00:
                if isGroup {
                    if workgroup == nil { workgroup = name }
                } else {
                    if computerName == nil { computerName = name }
                }
            case 0x1B, 0x1C:
                if workgroup == nil { workgroup = name }
            default:
                break
            }
        }

        if computerName == nil && workgroup == nil { return nil }
        return Result(computerName: computerName, workgroup: workgroup)
    }

    /// Advances `i` past a DNS-style name in `bytes`. Handles both length-prefixed
    /// labels (until a 0x00 root) and 2-byte compression pointers (0xC0 prefix).
    /// Returns false if the name is malformed / runs off the end.
    private static func skipName(in bytes: [UInt8], from i: inout Int) -> Bool {
        var labels = 0
        while i < bytes.count, labels < 128 {
            labels += 1
            let len = bytes[i]
            if len == 0 { i += 1; return true }
            if (len & 0xC0) == 0xC0 {
                guard i + 2 <= bytes.count else { return false }
                i += 2
                return true
            }
            // Reject reserved top label bits (0x40 / 0x80) per RFC 1035/1002.
            guard (len & 0xC0) == 0 else { return false }
            let next = i + 1 + Int(len)
            guard next <= bytes.count else { return false }
            i = next
        }
        return false
    }
}
