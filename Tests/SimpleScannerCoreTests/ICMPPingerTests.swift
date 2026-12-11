import XCTest
@testable import SimpleScannerCore

final class ICMPPingerTests: XCTestCase {
    func testChecksumMatchesRFC1071Example() {
        // Header 0x4500 0x0073 0x0000 0x4000 0x4011 [0x0000] 0xc0a8 0x0001 0xc0a8 0x00c7 → 0xb861
        let bytes: [UInt8] = [0x45, 0x00, 0x00, 0x73, 0x00, 0x00, 0x40, 0x00, 0x40, 0x11, 0x00, 0x00, 0xc0, 0xa8, 0x00, 0x01, 0xc0, 0xa8, 0x00, 0xc7]
        XCTAssertEqual(ICMPPinger.checksum(bytes), 0xb861)
    }

    func testLoopbackEchoReturnsReplyWithTTL() async throws {
        let pinger = try XCTUnwrap(ICMPPinger.shared)
        let reply = await pinger.ping(IPv4.uint32(from: "127.0.0.1")!, timeout: .seconds(2))
        XCTAssertNotNil(reply)
        XCTAssertEqual(reply?.ttl, 64)
        XCTAssertLessThan(reply?.rttMs ?? 1000, 500)
    }

    func testSweepFindsLoopbackAndMissesUnusedAlias() async throws {
        let pinger = try XCTUnwrap(ICMPPinger.shared)
        let found = Found()
        let report = await pinger.sweep([IPv4.uint32(from: "127.0.0.1")!, IPv4.uint32(from: "127.0.0.2")!], replyTimeout: .milliseconds(600), onReply: { found.add($0.address) })
        XCTAssertEqual(report.sent, 2)
        XCTAssertEqual(report.replies, 1)
        XCTAssertEqual(found.values, [IPv4.uint32(from: "127.0.0.1")!])
    }

    func testDiscoverReportsLoopbackAlive() async {
        let result = await NetworkScanner.discover("127.0.0.1")
        XCTAssertEqual(result?.via, .icmp)
    }

    func testParseEchoReplyRejectsMalformedIPv4IHLAndTruncatedPackets() {
        let ident: UInt16 = 0x1234
        let seq: UInt16 = 0x0007
        let sentAt: UInt64 = 0x0102_0304_0506_0708

        func makeIPv4Echo(versionIHL: UInt8, ttl: UInt8 = 64, icmpType: UInt8 = 0, replyIdent: UInt16 = ident, headerBytes: Int = 20) -> [UInt8] {
            var pkt = [UInt8](repeating: 0, count: headerBytes + 16)
            pkt[0] = versionIHL
            if headerBytes >= 9 { pkt[8] = ttl }
            pkt[headerBytes + 0] = icmpType
            pkt[headerBytes + 4] = UInt8(replyIdent >> 8)
            pkt[headerBytes + 5] = UInt8(replyIdent & 0xFF)
            pkt[headerBytes + 6] = UInt8(seq >> 8)
            pkt[headerBytes + 7] = UInt8(seq & 0xFF)
            for i in 0..<8 { pkt[headerBytes + 8 + i] = UInt8((sentAt >> (8 * UInt64(7 - i))) & 0xFF) }
            return pkt
        }

        // Valid 20-byte IPv4 header + 16-byte ICMP echo reply
        let valid = makeIPv4Echo(versionIHL: 0x45, ttl: 55)
        let parsed = ICMPPinger.parseEchoReply(valid, expectedIdent: ident)
        XCTAssertEqual(parsed?.sequence, seq)
        XCTAssertEqual(parsed?.ttl, 55)
        XCTAssertEqual(parsed?.sentAt, sentAt)

        // Malformed IPv4 IHL < 5 (IHL = 0 -> offset 0, IHL = 2 -> offset 8) MUST be rejected
        var bogusIHL0 = makeIPv4Echo(versionIHL: 0x40, headerBytes: 20)
        bogusIHL0[0] = 0x40
        XCTAssertNil(ICMPPinger.parseEchoReply(bogusIHL0, expectedIdent: ident))

        var bogusIHL2 = [UInt8](repeating: 0, count: 36)
        bogusIHL2[0] = 0x42 // version 4, IHL 2 (8 bytes < 20 minimum!)
        bogusIHL2[8] = 0    // fake ICMP echo reply type at offset 8
        bogusIHL2[12] = UInt8(ident >> 8)
        bogusIHL2[13] = UInt8(ident & 0xFF)
        XCTAssertNil(ICMPPinger.parseEchoReply(bogusIHL2, expectedIdent: ident))

        // IPv4 with options (IHL = 6 -> 24 bytes) truncated before 24+16 bytes
        let truncatedOptions = makeIPv4Echo(versionIHL: 0x46, headerBytes: 20)
        XCTAssertNil(ICMPPinger.parseEchoReply(truncatedOptions, expectedIdent: ident))

        // Wrong ICMP type (echo request = 8) or wrong ident
        XCTAssertNil(ICMPPinger.parseEchoReply(makeIPv4Echo(versionIHL: 0x45, icmpType: 8), expectedIdent: ident))
        XCTAssertNil(ICMPPinger.parseEchoReply(makeIPv4Echo(versionIHL: 0x45, replyIdent: 0x9999), expectedIdent: ident))
    }

    func testPingCancellationReturnsPromptly() async throws {
        let pinger = try XCTUnwrap(ICMPPinger.shared)
        let unreachable = IPv4.uint32(from: "192.0.2.1")! // RFC 5737 TEST-NET-1
        let start = Date()
        let task = Task { await pinger.ping(unreachable, timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(60))
        task.cancel()
        let reply = await task.value
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(reply)
        XCTAssertLessThan(elapsed, 0.8, "Cancelling ping() must return promptly instead of waiting full timeout")
    }

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var set = Set<UInt32>()
        func add(_ v: UInt32) { lock.withLock { _ = set.insert(v) } }
        var values: Set<UInt32> { lock.withLock { set } }
    }
}
