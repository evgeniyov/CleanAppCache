import XCTest
@testable import CleanAppCacheLib

final class MonitorHistoryTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CleanAppCache-MonitorHistoryTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        super.tearDown()
    }

    func testRetainsFullOneHourAtTwoSecondCadenceAndPrunesOlderPoints() {
        var snapshot = MonitorHistorySnapshot()
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        // 70 minutes at 2 s cadence = 2101 points (well above the old 300-point cap).
        for step in 0...2100 {
            let t = start.addingTimeInterval(Double(step) * 2)
            snapshot.recordForeground(cpu: Double(step % 100),
                                      mem: 55,
                                      netDown: 1024,
                                      netUp: 512,
                                      disk: 2048,
                                      gpu: 12,
                                      at: t)
        }

        let end = start.addingTimeInterval(2100 * 2)
        // Full 60 minutes (0...1800 inclusive = 1801 points) retained.
        XCTAssertEqual(snapshot.cpu.count, 1801)
        XCTAssertEqual(snapshot.cpu.first?.timestamp, end.addingTimeInterval(-3600))
        XCTAssertEqual(snapshot.cpu.last?.timestamp, end)

        // Slicing 1m vs 10m vs 1h returns distinct true-time subsets.
        let oneMin = snapshot.window(for: .cpu, from: end.addingTimeInterval(-60), to: end)
        let tenMin = snapshot.window(for: .cpu, from: end.addingTimeInterval(-600), to: end)
        let oneHour = snapshot.window(for: .cpu, from: end.addingTimeInterval(-3600), to: end)
        XCTAssertEqual(oneMin.count, 31)
        XCTAssertEqual(tenMin.count, 301)
        XCTAssertEqual(oneHour.count, 1801)
    }

    func testColdStartSkipsUnprimedDeltaMetricsWithoutBlockingInstantMetrics() {
        var snapshot = MonitorHistorySnapshot()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let t1 = t0.addingTimeInterval(2)

        snapshot.recordForeground(cpu: nil, mem: 64, netDown: nil, netUp: nil, disk: nil, gpu: 18, at: t0)
        XCTAssertTrue(snapshot.cpu.isEmpty)
        XCTAssertTrue(snapshot.netDown.isEmpty)
        XCTAssertTrue(snapshot.disk.isEmpty)
        XCTAssertEqual(snapshot.mem.map(\.value), [64])
        XCTAssertEqual(snapshot.gpu.map(\.value), [18])

        snapshot.recordForeground(cpu: 24, mem: 65, netDown: 4096, netUp: 1024, disk: 8192, gpu: 20, at: t1)
        XCTAssertEqual(snapshot.cpu.map(\.value), [24])
        XCTAssertEqual(snapshot.netDown.map(\.value), [4096])
        XCTAssertEqual(snapshot.disk.map(\.value), [8192])
        XCTAssertEqual(snapshot.mem.map(\.value), [64, 65])
    }

    func testBackgroundDeduplicatesAgainstForegroundAndContinuesWhenClosed() {
        var snapshot = MonitorHistorySnapshot()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        snapshot.recordForeground(cpu: 30, mem: 50, netDown: 0, netUp: 0, disk: 0, gpu: nil, at: t0)
        // Background tick 2 s later is skipped while foreground is active.
        snapshot.recordBackground(cpu: 99, mem: 99, gpu: 99, at: t0.addingTimeInterval(2))
        XCTAssertEqual(snapshot.cpu.map(\.value), [30])
        XCTAssertEqual(snapshot.mem.map(\.value), [50])
        // GPU had no foreground sample, so background GPU is recorded.
        XCTAssertEqual(snapshot.gpu.map(\.value), [99])

        // Next 5 s menu-bar tick (7 s after t0, 5 s after t0 + 2): Monitor is closed, so all background metrics record.
        snapshot.recordBackground(cpu: 35, mem: 52, gpu: 15, at: t0.addingTimeInterval(7))
        XCTAssertEqual(snapshot.cpu.map(\.value), [30, 35])
        XCTAssertEqual(snapshot.mem.map(\.value), [50, 52])
        XCTAssertEqual(snapshot.gpu.map(\.value), [99, 15])
    }

    func testSegmentsBreakAcrossRestartOrSleepGaps() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let points = [
            MonitorHistoryPoint(timestamp: t0, value: 20),
            MonitorHistoryPoint(timestamp: t0.addingTimeInterval(5), value: 25),
            MonitorHistoryPoint(timestamp: t0.addingTimeInterval(10), value: 22),
            // 10-minute gap (app quit & restarted).
            MonitorHistoryPoint(timestamp: t0.addingTimeInterval(610), value: 40),
            MonitorHistoryPoint(timestamp: t0.addingTimeInterval(612), value: 38),
        ]

        let segments = MonitorHistorySnapshot.segments(from: points)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].map(\.value), [20, 25, 22])
        XCTAssertEqual(segments[1].map(\.value), [40, 38])
    }

    func testBackwardClockJumpKeepsTimestampsMonotonic() {
        var snapshot = MonitorHistorySnapshot()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        snapshot.recordBackground(cpu: 10, mem: 40, gpu: nil, at: t0)
        snapshot.recordBackground(cpu: 20, mem: 45, gpu: nil, at: t0.addingTimeInterval(10))
        snapshot.recordBackground(cpu: 15, mem: 42, gpu: nil, at: t0.addingTimeInterval(5))

        XCTAssertEqual(snapshot.cpu.map(\.value), [10, 15])
        XCTAssertEqual(snapshot.cpu.map(\.timestamp), [t0, t0.addingTimeInterval(5)])
    }

    func testDecodingDropsExpiredAndFuturePointsWhateverTheirOrder() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let points = [-10.0, -4000, 10, -5].map {
            MonitorHistoryPoint(timestamp: now.addingTimeInterval($0), value: $0)
        }
        let encoded = try JSONEncoder().encode(MonitorHistorySnapshot(cpu: points))

        let decoded = try XCTUnwrap(MonitorHistorySnapshot.decode(from: encoded, now: now))
        XCTAssertEqual(decoded.cpu.map(\.value), [-10, -5])
    }

    func testLegacyV1HistoryMigratesWithReconstructedTimestamps() throws {
        struct Legacy: Encodable {
            var cpu: [Double]; var mem: [Double]
            var netDown: [Double]; var netUp: [Double]
            var disk: [Double]; var gpu: [Double]
            var savedAt: Date
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let savedAt = now.addingTimeInterval(-300) // 5 minutes ago
        let legacy = Legacy(cpu: [12, 18, 24], mem: [60, 61, 62],
                            netDown: [100, 200, 300], netUp: [10, 20, 30],
                            disk: [500, 600, 700], gpu: [5, 6, 7],
                            savedAt: savedAt)
        let encoded = try JSONEncoder().encode(legacy)

        let decoded = try XCTUnwrap(MonitorHistorySnapshot.decode(from: encoded, now: now))
        XCTAssertEqual(decoded.cpu.map(\.value), [12, 18, 24])
        XCTAssertEqual(decoded.cpu.first?.timestamp, savedAt.addingTimeInterval(-4))
        XCTAssertEqual(decoded.cpu.last?.timestamp, savedAt)
        XCTAssertEqual(decoded.mem.map(\.value), [60, 61, 62])
    }

    @MainActor
    func testStorePersistsAcrossRelaunchAndPrunesExpiredPoints() {
        let url = tempDir.appendingPathComponent("monitor-history.json")
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        let store1 = MonitorHistoryStore(fileURL: url, saveInterval: 300, now: base, observeLifecycle: false)
        // Old sample (70 min before reload) and recent sample (10 min before reload).
        store1.recordBackground(cpu: 11, mem: 41, gpu: nil, at: base)
        store1.recordBackground(cpu: 33, mem: 66, gpu: 19, at: base.addingTimeInterval(3600))
        store1.saveNow(at: base.addingTimeInterval(3600))

        // Simulate app relaunch 10 minutes later (total 70 min after first sample).
        let relaunch = base.addingTimeInterval(4200)
        let store2 = MonitorHistoryStore(fileURL: url, saveInterval: 300, now: relaunch, observeLifecycle: false)
        XCTAssertEqual(store2.data.cpu.map(\.value), [33])
        XCTAssertEqual(store2.data.mem.map(\.value), [66])
        XCTAssertEqual(store2.data.gpu.map(\.value), [19])
    }

    @MainActor
    func testBackgroundSamplesRewriteTheFileAtMostEveryFiveMinutes() {
        let url = tempDir.appendingPathComponent("monitor-history.json")
        let base = Date()
        let store = MonitorHistoryStore(fileURL: url, now: base, observeLifecycle: false)
        func savedCPU(at date: Date) -> [Double] {
            store.drainWrites()
            return MonitorHistoryStore(fileURL: url, now: date, observeLifecycle: false).data.cpu.map(\.value)
        }

        store.recordBackground(cpu: 1, mem: 50, gpu: nil, at: base)
        XCTAssertEqual(savedCPU(at: base), [1])
        let soon = base.addingTimeInterval(290)
        store.recordBackground(cpu: 2, mem: 50, gpu: nil, at: soon)
        XCTAssertEqual(savedCPU(at: soon), [1], "still inside the save interval")
        let later = base.addingTimeInterval(300)
        store.recordBackground(cpu: 3, mem: 50, gpu: nil, at: later)
        XCTAssertEqual(savedCPU(at: later), [1, 2, 3])
    }

    func testBlankChartIsExplainedOnlyForMetricsRecordedWhileMonitorIsOpen() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        func points(_ seconds: ClosedRange<Int>) -> [MonitorHistoryPoint] {
            stride(from: seconds.lowerBound, through: seconds.upperBound, by: 2).map {
                MonitorHistoryPoint(timestamp: start.addingTimeInterval(Double($0)), value: 1)
            }
        }
        for metric in [MonitorMetric.network, .disk] {
            XCTAssertEqual(metric.historyNoteKey(points: [], window: 600), "monitor.history.openOnly")
            XCTAssertEqual(metric.historyNoteKey(points: points(580...600), window: 600), "monitor.history.openOnly")
            // A short run at each edge leaves the middle blank.
            XCTAssertNotNil(metric.historyNoteKey(points: points(0...20) + points(580...600), window: 600))
            XCTAssertNil(metric.historyNoteKey(points: points(200...600), window: 600))
        }
        XCTAssertEqual(MonitorMetric.gpu.historyNoteKey(points: [], window: 600), "monitor.history.gpu")
        for metric in [MonitorMetric.cpu, .memory, .battery] {
            XCTAssertNil(metric.historyNoteKey(points: [], window: 600))
        }
    }

    @MainActor
    func testMonitorViewModelFlushesHistoryWhenWindowHides() async {
        let url = tempDir.appendingPathComponent("monitor-history.json")
        let store = MonitorHistoryStore(fileURL: url, saveInterval: 300, observeLifecycle: false)
        let now = Date()
        // Pre-seed save timestamp so periodic save won't fire on the first tick.
        store.recordBackground(cpu: 15, mem: 50, gpu: nil, at: now.addingTimeInterval(-10))
        store.saveNow(at: now.addingTimeInterval(-10))

        let snap = SystemSnapshot(
            cpuPercent: 48, perCorePercent: [48],
            memUsedBytes: 8_000_000_000, memTotalBytes: 16_000_000_000,
            memPressure: .normal, memPressurePercent: 50,
            memAppBytes: 4_000_000_000, memFileCacheBytes: 2_000_000_000,
            memWiredBytes: 1_500_000_000, memCompressedBytes: 500_000_000,
            swapUsedBytes: 0,
            netDownBytesPerSec: 2048, netUpBytesPerSec: 1024,
            netInterfaceBSDName: nil, netInterfaceName: nil, netLocalAddress: nil,
            netSessionDownBytes: 0, netSessionUpBytes: 0, netIdleSeconds: nil,
            diskReadBytesPerSec: 4096, diskWriteBytesPerSec: 4096, diskOpsPerSec: 10,
            storageDeviceName: nil, ssdEndurance: nil,
            processes: [], processListID: 1,
            uptimeSeconds: 3600, threadCount: 100, loadAverage1m: 1.0, displayCount: 1,
            batteryPercent: nil, batteryCharging: nil, batteryPowerSource: nil,
            batteryCycleCount: nil, batteryHealthPercent: nil,
            batteryCapacityMAh: nil, batteryDesignCapacityMAh: nil, powerAdapterWatts: nil,
            gpuPercent: 22,
            tempCPU: nil, tempGPU: nil, tempBattery: nil, tempOrigin: TempOrigin(),
            freqECluster: nil, freqPCluster: nil, freqGPU: nil,
            deltasValid: true
        )

        let vm = MonitorViewModel(
            machineInfo: MachineInfo(model: "fixture", chip: "fixture", totalCores: 1,
                                     perfCores: 1, effCores: 0, clusterMap: nil),
            sample: { (snap, false) },
            historyStore: store
        )

        let sampled = expectation(description: "monitor tick applied")
        let sub = vm.$snapshot.compactMap { $0 }.prefix(1).sink { _ in sampled.fulfill() }
        vm.start()
        await fulfillment(of: [sampled], timeout: 3)

        // Hiding the window must flush the new 48% CPU point to disk.
        vm.setVisible(false)
        // Drain the serial I/O queue by waiting for disk file to reflect the write.
        store.saveNow()
        vm.stop()
        withExtendedLifetime(sub) {}

        let reloaded = MonitorHistoryStore(fileURL: url, observeLifecycle: false)
        XCTAssertEqual(reloaded.data.cpu.map(\.value), [15, 48])
        XCTAssertEqual(reloaded.data.disk.map(\.value), [8192])
    }
}
