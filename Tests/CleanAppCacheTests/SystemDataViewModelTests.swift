import XCTest
@testable import CleanAppCacheLib

@MainActor
final class SystemDataViewModelTests: XCTestCase {
    private let snapshot = TMSnapshot(id: "fixture", dateToken: "2026-10-01-120000", date: nil)
    /// Never the shared journal: it is the user's own file.
    private let journal = FileManager.default.temporaryDirectory
        .appendingPathComponent("snapshot_history_\(UUID().uuidString)", isDirectory: true)
    private lazy var history = CleanupHistory(directory: journal)

    override func tearDown() {
        try? FileManager.default.removeItem(at: journal)
        super.tearDown()
    }

    @MainActor
    private final class ScanProbe {
        var pending: CheckedContinuation<SystemDataManager.ScanOutcome, Never>?

        func scan() async -> SystemDataManager.ScanOutcome {
            await withCheckedContinuation { pending = $0 }
        }

        func finish(snapshots: [TMSnapshot]) {
            pending?.resume(returning: .init(components: [], snapshots: snapshots))
            pending = nil
        }
    }

    func testScanAndSingleDeletionCannotOverlap() async throws {
        let probe = ScanProbe()
        let dateToken = snapshot.dateToken
        let manager = SystemDataManager(runner: { _, args in
            XCTAssertEqual(args, ["deletelocalsnapshots", dateToken])
            return .init(stdout: "", stderr: "", status: 0)
        })
        let vm = SystemDataViewModel(manager: manager, scan: { await probe.scan() }, history: history)
        vm.snapshots = [snapshot]

        vm.scan()
        try await waitUntil { probe.pending != nil }
        XCTAssertFalse(vm.deleteSnapshot(snapshot))
        vm.thinAllSnapshots()
        XCTAssertFalse(vm.isDeletingSnapshot)

        probe.finish(snapshots: [snapshot])
        try await waitUntil { !vm.isBusy }
        XCTAssertTrue(vm.deleteSnapshot(snapshot))
        vm.scan()
        XCTAssertFalse(vm.isScanning)
        try await waitUntil { !vm.isBusy }
        XCTAssertTrue(vm.snapshots.isEmpty)
        XCTAssertFalse(vm.deleteSnapshot(snapshot))
        XCTAssertEqual(history.records.map(\.source), [.snapshots])
        XCTAssertEqual(history.records.map(\.itemCount), [1])
        XCTAssertEqual(history.totalFreedBytes, 0)
    }

    func testRefusedDeletionIsNotRecorded() async throws {
        let manager = SystemDataManager(runner: { _, _ in .init(stdout: "", stderr: "not permitted", status: 1) })
        let vm = SystemDataViewModel(manager: manager, scan: { .init(components: [], snapshots: nil) }, history: history)
        vm.snapshots = [snapshot]
        XCTAssertTrue(vm.deleteSnapshot(snapshot))
        try await waitUntil { !vm.isBusy }
        vm.thinAllSnapshots()
        try await waitUntil { !vm.isBusy }
        XCTAssertTrue(history.records.isEmpty)
    }

    func testThinKeepsEditsDisabledUntilItsRefreshFinishes() async throws {
        let probe = ScanProbe()
        let manager = SystemDataManager(runner: { _, args in
            // The screen's list is stale: one more snapshot exists by now.
            if args.first == "listlocalsnapshots" {
                return .init(stdout: "com.apple.TimeMachine.2026-10-01-120000.local\ncom.apple.TimeMachine.2026-10-01-130000.local\ncom.apple.TimeMachine.2026-10-01-140000.local",
                             stderr: "", status: 0)
            }
            XCTAssertEqual(args.first, "thinlocalsnapshots")
            return .init(stdout: "", stderr: "", status: 0)
        })
        let vm = SystemDataViewModel(manager: manager, scan: { await probe.scan() }, history: history)
        vm.snapshots = [snapshot]

        vm.thinAllSnapshots()
        try await waitUntil { probe.pending != nil }
        XCTAssertTrue(vm.isBusy)
        XCTAssertFalse(vm.deleteSnapshot(snapshot))
        let kept = TMSnapshot(id: "com.apple.TimeMachine.2026-10-01-140000.local", dateToken: "2026-10-01-140000", date: nil)
        probe.finish(snapshots: [kept])
        try await waitUntil { !vm.isBusy }
        XCTAssertEqual(vm.snapshots.map(\.id), [kept.id])
        XCTAssertEqual(history.records.map(\.itemCount), [2], "only what tmutil removed is counted")
    }

    private enum FixtureError: Error { case timeout }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw FixtureError.timeout
    }
}
