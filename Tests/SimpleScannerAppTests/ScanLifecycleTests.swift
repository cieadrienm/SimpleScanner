import XCTest
@testable import SimpleScanner
@testable import SimpleScannerCore

@MainActor
final class ScanLifecycleTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func stream(_ ip: String) -> AsyncStream<ScanEvent> {
        AsyncStream {
            $0.yield(.host(Host(ip: ip, status: .alive)))
            $0.yield(.progress(scanned: 1, total: 1))
            $0.yield(.done)
            $0.finish()
        }
    }

    func testDeepRunCompletesOnlyAfterBannersAndThenSchedulesRescan() async {
        let gate = BannerGate()
        var operations = ScanController.Operations()
        operations.scan = { [self] _, _ in stream("10.0.0.1") }
        operations.probe = { _, _ in [80] }
        operations.banner = { _, _ in await gate.read() }
        let controller = ScanController(operations: operations)
        defer { controller.stop() }
        controller.rangeInput = "10.0.0.1"
        controller.profile = .deep
        controller.rescanInterval = .s30
        controller.start()
        await waitUntil { controller.phase == .banners }
        XCTAssertTrue(controller.isScanning)
        XCTAssertNil(controller.nextRescanAt)
        await gate.release("Example")
        await waitUntil { !controller.isScanning }
        XCTAssertEqual(controller.state, .done(scanned: 1, total: 1))
        XCTAssertEqual(controller.hosts.first?.serviceTitle, "Example")
        XCTAssertEqual(controller.hosts.first?.openPorts, [80])
        XCTAssertNotNil(controller.nextRescanAt)
    }

    func testStopAndImmediateRestartRejectsOldDiscoveryEvents() async {
        var producers: [AsyncStream<ScanEvent>.Continuation] = []
        var operations = ScanController.Operations()
        operations.scan = { _, _ in AsyncStream { producers.append($0) } }
        let controller = ScanController(operations: operations)
        defer { controller.stop(); producers.forEach { $0.finish() } }
        controller.rangeInput = "10.0.0.1"
        controller.start()
        controller.stop()
        XCTAssertEqual(controller.state, .stopped(scanned: 0, total: 1))
        controller.rangeInput = "10.0.0.2"
        controller.start()
        producers[0].yield(.host(Host(ip: "10.0.0.1", status: .alive)))
        producers[0].yield(.done)
        producers[0].finish()
        producers[1].yield(.host(Host(ip: "10.0.0.2", status: .alive)))
        producers[1].yield(.progress(scanned: 1, total: 1))
        producers[1].finish()
        await waitUntil { !controller.isScanning }
        XCTAssertEqual(controller.hosts.map(\.ip), ["10.0.0.2"])
    }

    func testSnapshotLoadCancelsDeepPortsAndIgnoresLateResults() async {
        let gate = PortGate()
        var operations = ScanController.Operations()
        operations.scan = { [self] _, _ in stream("10.0.0.1") }
        operations.probe = { _, _ in await gate.read() }
        let controller = ScanController(operations: operations)
        defer { controller.stop() }
        controller.rangeInput = "10.0.0.1"
        controller.profile = .deep
        controller.rescanInterval = .s30
        controller.start()
        await waitUntil { controller.portScanInProgress }
        let snapshot = ScanSnapshot(version: 1, createdAt: Date(), rangeInput: "10.0.0.9",
                                    hosts: [], labels: [:])
        controller.applySnapshot(snapshot)
        await gate.release()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(controller.isScanning)
        XCTAssertFalse(controller.portScanInProgress)
        XCTAssertTrue(controller.hosts.isEmpty)
        XCTAssertEqual(controller.rangeInput, "10.0.0.9")
        XCTAssertNil(controller.nextRescanAt)
    }

    func testImportedTargetsCanRunAndScheduleRescanWithoutRangeText() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try "10.0.0.7".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        var received: [String] = []
        var operations = ScanController.Operations()
        operations.scan = { [self] targets, _ in
            received = targets
            return stream(targets[0])
        }
        let controller = ScanController(operations: operations)
        defer { controller.stop() }
        try controller.loadImportedFile(url: url)
        controller.rescanInterval = .s30
        XCTAssertEqual(controller.rangeInput, "")
        XCTAssertTrue(controller.canStart)
        controller.start()
        await waitUntil { !controller.isScanning }
        XCTAssertEqual(received, ["10.0.0.7"])
        XCTAssertNotNil(controller.nextRescanAt)
    }

    func testStopDuringBannerDoesNotCompleteOrScheduleRescan() async {
        let gate = BannerGate()
        var operations = ScanController.Operations()
        operations.scan = { [self] _, _ in stream("10.0.0.1") }
        operations.probe = { _, _ in [80] }
        operations.banner = { _, _ in await gate.read() }
        let controller = ScanController(operations: operations)
        controller.rangeInput = "10.0.0.1"
        controller.profile = .deep
        controller.rescanInterval = .s30
        controller.start()
        await waitUntil { controller.phase == .banners }
        controller.stop()
        await gate.release("Stale banner")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.state, .stopped(scanned: 1, total: 1))
        XCTAssertNil(controller.hosts.first?.serviceTitle)
        XCTAssertNil(controller.nextRescanAt)
    }

    func testStandalonePortScanRecordsPositiveDuration() async {
        var operations = ScanController.Operations()
        operations.scan = { [self] _, _ in stream("10.0.0.1") }
        operations.probe = { _, _ in
            try? await Task.sleep(for: .milliseconds(35))
            return [80, 443]
        }
        let controller = ScanController(operations: operations)
        defer { controller.stop() }
        controller.rangeInput = "10.0.0.1"
        controller.profile = .quick
        controller.start()
        await waitUntil { !controller.isScanning }

        guard let hostID = controller.hosts.first?.id else {
            XCTFail("Expected scanned host")
            return
        }
        controller.runPortScan(ports: [80, 443], fetchBanners: false, targetIds: [hostID])
        await waitUntil { !controller.isScanning }
        XCTAssertGreaterThan(controller.lastDuration ?? 0, 0.01)
    }

    func testEnglishFormatCountAndHeadlessSyntheticLabels() {
        let prev = Localization.current
        defer { Localization.set(prev, persist: false) }
        Localization.set(.en, persist: false)

        XCTAssertEqual(Format.count(0, "device"), "0 devices")
        XCTAssertEqual(Format.count(1, "device"), "1 device")
        XCTAssertEqual(Format.count(2, "device"), "2 devices")

        let model = AppModel(startServices: false)
        SyntheticScan.load(into: model)
        let studio = model.scan.hosts.first { $0.ip == "192.168.1.12" }
        XCTAssertNotNil(studio)
        if let studio {
            XCTAssertEqual(model.scan.label(for: studio), "Booth Mac Studio #stage")
        }
    }

    func testSortByNameUsesUserLabelSearchMatchesLocalizedServiceAndBuildDateLabel() {
        let prev = Localization.current
        defer { Localization.set(prev, persist: false) }
        Localization.set(.en, persist: false)

        let model = AppModel(startServices: false)
        let hostA = Host(ip: "10.0.0.10", hostname: "zzz.local", mac: "AA:BB:CC:00:00:01", services: ["Partage d'écran"], status: .alive)
        let hostB = Host(ip: "10.0.0.20", hostname: "bbb.local", mac: "AA:BB:CC:00:00:02", status: .alive)
        let snapshot = ScanSnapshot(
            version: 1,
            createdAt: Date(),
            rangeInput: "10.0.0.0/24",
            hosts: [hostA, hostB].map(ScanSnapshot.HostRecord.init),
            labels: ["AA:BB:CC:00:00:01": "AAA Booth"]
        )
        model.scan.applySnapshot(snapshot)

        // Sorting by Name must sort by the displayed title (user label "AAA Booth" before "bbb.local")
        model.sortKey = .name
        model.sortAscending = true
        XCTAssertEqual(model.visibleHosts.map(\.ip), ["10.0.0.10", "10.0.0.20"])

        // Searching in English for localized service "screen sharing" must match internal "Partage d'écran"
        model.scan.searchQuery = "screen sharing"
        XCTAssertEqual(model.visibleHosts.map(\.ip), ["10.0.0.10"])

        // AppVersion.buildDateLabel with nil build must not emit a dangling "Build · "
        let ver = AppVersion(version: "1.0.1", build: nil, buildDate: "2026-12-11 14:44")
        XCTAssertEqual(ver.buildDateLabel, "2026-12-11 14:44")
    }

    func testCLIHelpFlagDetectionAndBilingualUsageText() {
        let prev = Localization.current
        defer { Localization.set(prev, persist: false) }

        XCTAssertTrue(HeadlessScan.isHelpRequested(["--help"]))
        XCTAssertTrue(HeadlessScan.isHelpRequested(["-h"]))
        XCTAssertTrue(HeadlessScan.isHelpRequested(["--lang", "en", "--help"]))
        XCTAssertFalse(HeadlessScan.isHelpRequested(["--scan", "10.0.0.1"]))
        XCTAssertFalse(HeadlessScan.isHelpRequested([]))

        Localization.set(.fr, persist: false)
        let frHelp = HeadlessScan.cliHelpText
        XCTAssertTrue(frHelp.contains("--scan"))
        XCTAssertTrue(frHelp.contains("--snapshot"))
        XCTAssertTrue(frHelp.contains("--self-test"))
        XCTAssertTrue(frHelp.contains("--version"))
        XCTAssertTrue(frHelp.contains("--help"))
        XCTAssertTrue(frHelp.contains("cie Adrien M"))

        Localization.set(.en, persist: false)
        let enHelp = HeadlessScan.cliHelpText
        XCTAssertTrue(enHelp.contains("Usage:"))
        XCTAssertTrue(enHelp.contains("--scan"))
        XCTAssertTrue(enHelp.contains("--help"))
        XCTAssertTrue(enHelp.contains("cie Adrien M"))
    }
}

private actor BannerGate {
    private var continuation: CheckedContinuation<String?, Never>?
    private var released = false
    private var value: String?
    func read() async -> String? {
        if released { return value }
        return await withCheckedContinuation { continuation = $0 }
    }
    func release(_ value: String) {
        released = true
        self.value = value
        continuation?.resume(returning: value)
        continuation = nil
    }
}
private actor PortGate {
    private var continuation: CheckedContinuation<[Int], Never>?
    private var released = false
    func read() async -> [Int] {
        if released { return [80] }
        return await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume(returning: [80])
        continuation = nil
    }
}
