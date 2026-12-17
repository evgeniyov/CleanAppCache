import XCTest
@testable import CleanAppCacheLib

@MainActor
final class DuplicateUndoTests: XCTestCase {
    func testUndoVerifiesTheRestoredCopyAndAllowsMovingItAgain() async throws {
        try await checkUndo(editedWhileTrashed: false)
    }

    func testUndoDoesNotReinstateAChangedCopyInTheDuplicateGroup() async throws {
        try await checkUndo(editedWhileTrashed: true)
    }

    private func checkUndo(editedWhileTrashed: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("duplicate-undo-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("trash")
        let fixtures = root.appendingPathComponent("fixtures")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: fixtures, withIntermediateDirectories: true)
        for name in ["keep", "extra"] {
            try Data("same bytes".utf8).write(to: fixtures.appendingPathComponent(name))
        }
        let scan = await DuplicateFinder.shared.findDuplicates(in: fixtures, minSize: 1) { _, _ in }
        let group = try XCTUnwrap(scan.groups.first)
        let copy = try XCTUnwrap(group.files.first { $0.name == "extra" })
        let vm = DuplicatesViewModel(preflight: { DuplicateFinder.isUnchanged($0) }, mover: { source in
            let destination = bin.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }, history: CleanupHistory(directory: root), invalidateStorage: { _ in })
        vm.groups = [group]
        vm.selectedForDeletion = [copy.id]

        let previousToasts = Set(ToastCenter.shared.toasts.map(\.id))
        await vm.deleteSelected()
        XCTAssertFalse(fm.fileExists(atPath: copy.path))
        if editedWhileTrashed {
            let file = try FileHandle(forWritingTo: bin.appendingPathComponent(copy.name))
            try file.write(contentsOf: Data("new bytes!".utf8))
            try file.close()
        }
        let undo = try XCTUnwrap(ToastCenter.shared.toasts.first {
            !previousToasts.contains($0.id) && $0.action != nil
        })
        ToastCenter.shared.runAction(undo)
        for _ in 0..<200 where vm.isDeleting { try await Task.sleep(nanoseconds: 5_000_000) }

        XCTAssertFalse(vm.isDeleting)
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
        if editedWhileTrashed {
            XCTAssertTrue(vm.groups.isEmpty)
            XCTAssertEqual(try Data(contentsOf: copy.url), Data("new bytes!".utf8))
        } else {
            let refreshed = try XCTUnwrap(vm.groups.first?.files.first { $0.url == copy.url })
            XCTAssertTrue(DuplicateFinder.isUnchanged(refreshed))
            vm.selectedForDeletion = [refreshed.id]
            await vm.deleteSelected()
            XCTAssertFalse(fm.fileExists(atPath: copy.path))
        }
    }

    func testIdleCancelScanPreservesUndoAndSkippedSummaryAfterDelete() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("duplicate-idle-cancel-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("trash")
        let fixtures = root.appendingPathComponent("fixtures")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: fixtures, withIntermediateDirectories: true)
        for name in ["keep", "extra"] {
            try Data("same bytes".utf8).write(to: fixtures.appendingPathComponent(name))
        }
        let scan = await DuplicateFinder.shared.findDuplicates(in: fixtures, minSize: 1) { _, _ in }
        let group = try XCTUnwrap(scan.groups.first)
        let copy = try XCTUnwrap(group.files.first { $0.name == "extra" })
        var skipped = ScanSkipSummary()
        skipped.record(fixtures.appendingPathComponent("protected"), reason: .unreadable)

        let vm = DuplicatesViewModel(preflight: { DuplicateFinder.isUnchanged($0) }, mover: { source in
            let destination = bin.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }, history: CleanupHistory(directory: root), invalidateStorage: { _ in })
        vm.groups = [group]
        vm.result = DuplicateScanResult(groups: [group], duration: 1.5, skipped: skipped)
        vm.selectedForDeletion = [copy.id]

        let previousToasts = Set(ToastCenter.shared.toasts.map(\.id))
        await vm.deleteSelected()
        XCTAssertEqual(vm.result?.skipped.totalCount, 1)

        // Switching tabs calls `cancelScan()` while idle; Undo must still restore UI state.
        vm.cancelScan()

        let undo = try XCTUnwrap(ToastCenter.shared.toasts.first {
            !previousToasts.contains($0.id) && $0.action != nil
        })
        ToastCenter.shared.runAction(undo)
        for _ in 0..<200 where vm.isDeleting { try await Task.sleep(nanoseconds: 5_000_000) }

        XCTAssertEqual(vm.groups.count, 1)
        XCTAssertEqual(vm.result?.skipped.totalCount, 1)
    }

    func testDeleteRemovesAlreadyGoneCopiesFromGroups() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("duplicate-gone-\(UUID().uuidString)")
        let fixtures = root.appendingPathComponent("fixtures")
        try fm.createDirectory(at: fixtures, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for name in ["keep", "extra"] {
            try Data("same bytes".utf8).write(to: fixtures.appendingPathComponent(name))
        }
        let scan = await DuplicateFinder.shared.findDuplicates(in: fixtures, minSize: 1) { _, _ in }
        let group = try XCTUnwrap(scan.groups.first)
        let copy = try XCTUnwrap(group.files.first { $0.name == "extra" })

        let vm = DuplicatesViewModel(preflight: { file in
            if file.url == copy.url { try? FileManager.default.removeItem(at: file.url) }
            return true
        }, mover: { url in
            XCTFail("Already-gone copy should not invoke mover")
            return url
        }, history: CleanupHistory(directory: root), invalidateStorage: { _ in })
        vm.groups = [group]
        vm.selectedForDeletion = [copy.id]

        await vm.deleteSelected()
        XCTAssertTrue(vm.groups.isEmpty)
    }
}
