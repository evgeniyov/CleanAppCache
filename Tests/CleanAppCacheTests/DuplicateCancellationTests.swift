import XCTest
import CryptoKit
@testable import CleanAppCacheLib

final class DuplicateCancellationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("duplicate-cancellation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func file(_ name: String, data: Data) throws -> DuplicateFile {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        return DuplicateFile(url: url, size: UInt64(data.count), modified: nil)
    }

    func testFullAndPartialHashesMatchSHA256WithoutCancellation() throws {
        let bytes = Data(repeating: 42, count: 1_048_576 + 37)
        let candidate = try file("candidate", data: bytes)

        XCTAssertEqual(DuplicateFinder.hash(candidate), Data(SHA256.hash(data: bytes)))
        XCTAssertEqual(DuplicateFinder.hash(candidate, limit: 65_536),
                       Data(SHA256.hash(data: bytes.prefix(65_536))))
    }

    func testHashingALargeFileDoesNotKeepItInMemory() async throws {
        let url = root.appendingPathComponent("large")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        let size: UInt64 = 256 * 1_048_576
        try handle.truncate(atOffset: size)   // sparse: takes no disk space
        try handle.close()
        let candidate = DuplicateFile(url: url, size: size, modified: nil)

        // Detached like the scan, so no surrounding autorelease pool drains it.
        let growth = await Task.detached { () -> UInt64 in
            let before = Self.footprint()
            var peak = before
            XCTAssertNotNil(DuplicateFinder.hash(candidate) { handle, amount in
                peak = max(peak, Self.footprint())
                return try handle.read(upToCount: amount)
            })
            return peak - before
        }.value

        XCTAssertLessThan(growth, 64 * 1_048_576)
    }

    private static func footprint() -> UInt64 {
        var usage = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, $0)
            }
        }
        XCTAssertEqual(status, 0)
        return usage.ri_phys_footprint
    }

    func testHashingLeavesCoresForTheRestOfTheSystem() {
        XCTAssertEqual(DuplicateFinder.hashConcurrency(cores: 1), 2)
        XCTAssertEqual(DuplicateFinder.hashConcurrency(cores: 6), 3)
        XCTAssertEqual(DuplicateFinder.hashConcurrency(cores: 10), 4)
        XCTAssertEqual(DuplicateFinder.hashConcurrency(cores: 24), 4)
    }

    func testScanFlagCancelsBetweenReadsWithoutHashingTheRestOfTheFile() throws {
        let candidate = try file("candidate", data: Data(repeating: 42, count: 1_048_576 + 37))
        let flag = CancellationFlag()
        var reads = 0

        let digest = DuplicateFinder.hash(candidate, flag: flag) { handle, amount in
            let chunk = try handle.read(upToCount: amount)
            reads += 1
            flag.cancel()
            return chunk
        }

        XCTAssertNil(digest, "an interrupted hash cannot confirm a duplicate")
        XCTAssertEqual(reads, 1, "cancellation must stop before the next chunk")
    }

    func testTaskCancellationDuringAReadStopsBeforeTheNextChunk() async throws {
        let candidate = try file("candidate", data: Data(repeating: 42, count: 1_048_576 + 37))

        let outcome = await Task.detached {
            var reads = 0
            let digest = DuplicateFinder.hash(candidate) { handle, amount in
                let chunk = try handle.read(upToCount: amount)
                reads += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return chunk
            }
            return (digest, reads, Task.isCancelled)
        }.value

        XCTAssertTrue(outcome.2)
        XCTAssertNil(outcome.0)
        XCTAssertEqual(outcome.1, 1)
    }

    func testAlreadyCancelledFlagDoesNotReadAnyContent() throws {
        let candidate = try file("candidate", data: Data("fixture".utf8))
        let flag = CancellationFlag()
        flag.cancel()

        let digest = DuplicateFinder.hash(candidate, flag: flag) { _, _ in
            XCTFail("a cancelled scan must not start another read")
            return nil
        }

        XCTAssertNil(digest)
    }

    func testCancellingOneScanDoesNotCancelTheNextScan() async throws {
        let bytes = Data("identical fixture content".utf8)
        _ = try file("a", data: bytes)
        _ = try file("b", data: bytes)
        let flag = CancellationFlag()
        flag.cancel()
        let finder = DuplicateFinder.shared

        let cancelled = await finder.findDuplicates(in: root, minSize: 1, flag: flag) { _, _ in }
        let next = await finder.findDuplicates(in: root, minSize: 1) { _, _ in }

        XCTAssertTrue(cancelled.groups.isEmpty)
        XCTAssertEqual(next.groups.count, 1)
        XCTAssertEqual(next.groups.first?.files.count, 2)
        for candidate in try XCTUnwrap(next.groups.first).files {
            XCTAssertTrue(DuplicateFinder.isUnchanged(candidate))
        }
    }
}
