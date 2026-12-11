import XCTest
@testable import SimpleScannerCore

final class DNSResolverTests: XCTestCase {

    /// `reverseLookup`'s timeout must bound wall-clock time even though the
    /// underlying `getnameinfo()` call is blocking and not cooperatively
    /// cancellable — the system resolver can take several seconds (or longer)
    /// to give up on a non-routable address, far past the requested timeout.
    func testReverseLookupHonorsTimeout() async {
        // TEST-NET-1 (RFC 5737): guaranteed non-routable, and NI_NAMEREQD means
        // getnameinfo() has to exhaust the system resolver's own (much longer)
        // timeout before giving up on its own.
        let start = Date()
        let result = await DNSResolver.reverseLookup("192.0.2.1", timeout: .milliseconds(300))
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, 1.5, "reverseLookup should return near the requested timeout, not wait on the blocking lookup")
    }

    func testReverseLookupRespondsImmediatelyToTaskCancellation() async {
        let start = Date()
        let task = Task {
            await DNSResolver.reverseLookup("192.0.2.1", timeout: .seconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.value
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, 0.8, "reverseLookup must unwind immediately when its task is cancelled instead of waiting for the full 5 s timeout")
    }
}
