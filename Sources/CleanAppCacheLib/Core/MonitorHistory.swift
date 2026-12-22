import AppKit
import Foundation

/// A single timestamped sample in a Monitor metric time series.
public struct MonitorHistoryPoint: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let value: Double

    public init(timestamp: Date, value: Double) {
        self.timestamp = timestamp
        self.value = value
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp = "t"
        case value = "v"
    }
}

/// Which time-series channel a Monitor chart plots.
public enum MonitorHistorySeries: String, CaseIterable, Sendable {
    case cpu
    case memory
    case netDown
    case netUp
    case disk
    case gpu
}

/// Timestamped rolling histories for the Monitor charts (up to one hour).
///
/// Pure value type so pruning, deduplication, window slicing, gap splitting and
/// backward-compatible decoding can be tested without touching the filesystem.
public struct MonitorHistorySnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 2
    /// Matches the widest chart window (`1h`).
    public static let retention: TimeInterval = 3600
    /// Hard per-series cap (3600 s at 2 s cadence = 1800 points, plus headroom).
    public static let maxPointsPerSeries = 1900
    /// Background 5 s ticks skip a metric when foreground 2 s sampling already
    /// recorded it within this window.
    public static let backgroundMinGap: TimeInterval = 3.5
    /// Consecutive points further apart than this start a new chart segment so
    /// app restarts, sleep and closed-screen spans appear as real gaps.
    public static let gapThreshold: TimeInterval = 30

    public var version: Int
    public var cpu: [MonitorHistoryPoint]
    public var mem: [MonitorHistoryPoint]
    public var netDown: [MonitorHistoryPoint]
    public var netUp: [MonitorHistoryPoint]
    public var disk: [MonitorHistoryPoint]
    public var gpu: [MonitorHistoryPoint]

    public init(version: Int = currentVersion,
                cpu: [MonitorHistoryPoint] = [],
                mem: [MonitorHistoryPoint] = [],
                netDown: [MonitorHistoryPoint] = [],
                netUp: [MonitorHistoryPoint] = [],
                disk: [MonitorHistoryPoint] = [],
                gpu: [MonitorHistoryPoint] = []) {
        self.version = version
        self.cpu = cpu
        self.mem = mem
        self.netDown = netDown
        self.netUp = netUp
        self.disk = disk
        self.gpu = gpu
    }

    public func points(for series: MonitorHistorySeries) -> [MonitorHistoryPoint] {
        switch series {
        case .cpu:     return cpu
        case .memory:  return mem
        case .netDown: return netDown
        case .netUp:   return netUp
        case .disk:    return disk
        case .gpu:     return gpu
        }
    }

    /// Points inside `[start, end]` in chronological order.
    public func window(for series: MonitorHistorySeries,
                       from start: Date,
                       to end: Date) -> [MonitorHistoryPoint] {
        guard start <= end else { return [] }
        return points(for: series).filter { $0.timestamp >= start && $0.timestamp <= end }
    }

    /// Splits a sorted series into contiguous runs separated by gaps wider than
    /// `maxGap`. Each run can be drawn as an independent line/fill segment.
    public static func segments(from points: [MonitorHistoryPoint],
                                maxGap: TimeInterval = gapThreshold) -> [[MonitorHistoryPoint]] {
        guard !points.isEmpty else { return [] }
        var result: [[MonitorHistoryPoint]] = []
        var current: [MonitorHistoryPoint] = [points[0]]
        for point in points.dropFirst() {
            if point.timestamp.timeIntervalSince(current[current.count - 1].timestamp) > maxGap {
                result.append(current)
                current = [point]
            } else {
                current.append(point)
            }
        }
        result.append(current)
        return result
    }

    /// Records a foreground Monitor sample (2 s cadence). Nil delta metrics
    /// (first cold-start tick or post-sleep baseline reset) are skipped so
    /// synthetic zeros never pollute the graph.
    public mutating func recordForeground(cpu: Double?,
                                          mem: Double,
                                          netDown: Double?,
                                          netUp: Double?,
                                          disk: Double?,
                                          gpu: Double?,
                                          at date: Date) {
        if let cpu { Self.append(&self.cpu, value: cpu, at: date) }
        Self.append(&self.mem, value: mem, at: date)
        if let netDown { Self.append(&self.netDown, value: netDown, at: date) }
        if let netUp { Self.append(&self.netUp, value: netUp, at: date) }
        if let disk { Self.append(&self.disk, value: disk, at: date) }
        if let gpu { Self.append(&self.gpu, value: gpu, at: date) }
        prune(asOf: date)
    }

    /// Records a lightweight background menu-bar sample (5 s cadence, up to
    /// 15 s while the display sleeps).
    /// Skips any metric that already has a fresher reading within
    /// `backgroundMinGap` (for example while Monitor is actively sampling).
    public mutating func recordBackground(cpu: Double?,
                                          mem: Double,
                                          gpu: Double?,
                                          at date: Date) {
        if let cpu { Self.appendBackground(&self.cpu, value: cpu, at: date) }
        Self.appendBackground(&self.mem, value: mem, at: date)
        if let gpu { Self.appendBackground(&self.gpu, value: gpu, at: date) }
        prune(asOf: date)
    }

    /// Drops points older than the 1-hour retention window or dated in the
    /// future relative to `now` (guards against wall-clock jumps).
    public mutating func prune(asOf now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        Self.pruneSeries(&cpu, cutoff: cutoff, now: now)
        Self.pruneSeries(&mem, cutoff: cutoff, now: now)
        Self.pruneSeries(&netDown, cutoff: cutoff, now: now)
        Self.pruneSeries(&netUp, cutoff: cutoff, now: now)
        Self.pruneSeries(&disk, cutoff: cutoff, now: now)
        Self.pruneSeries(&gpu, cutoff: cutoff, now: now)
    }

    /// Decodes either the current timestamped format (v2) or the legacy v1
    /// bare-array format saved by earlier versions, pruning to the last hour.
    public static func decode(from data: Data, now: Date) -> MonitorHistorySnapshot? {
        let decoder = JSONDecoder()
        if var modern = try? decoder.decode(MonitorHistorySnapshot.self, from: data),
           modern.version >= currentVersion {
            modern.prune(asOf: now)
            return modern
        }
        if let legacy = try? decoder.decode(LegacyHistoryFile.self, from: data) {
            var migrated = legacy.migrated()
            migrated.prune(asOf: now)
            return migrated
        }
        return nil
    }

    private static func append(_ series: inout [MonitorHistoryPoint],
                               value: Double,
                               at date: Date) {
        guard value.isFinite else { return }
        if let last = series.last, date < last.timestamp {
            // Wall clock stepped backward: trim points newer than `date` so
            // timestamps remain strictly non-decreasing.
            series.removeAll { $0.timestamp > date }
        }
        series.append(MonitorHistoryPoint(timestamp: date, value: value))
    }

    private static func appendBackground(_ series: inout [MonitorHistoryPoint],
                                         value: Double,
                                         at date: Date) {
        if let last = series.last {
            let delta = date.timeIntervalSince(last.timestamp)
            if delta >= 0 && delta < Self.backgroundMinGap { return }
        }
        append(&series, value: value, at: date)
    }

    private static func pruneSeries(_ series: inout [MonitorHistoryPoint],
                                    cutoff: Date,
                                    now: Date) {
        // `append` keeps a series in time order, so its ends say whether
        // anything has expired without a walk over every point.
        if let first = series.first, let last = series.last,
           first.timestamp < cutoff || last.timestamp > now {
            series.removeAll { $0.timestamp < cutoff || $0.timestamp > now }
        }
        if series.count > maxPointsPerSeries {
            series.removeFirst(series.count - maxPointsPerSeries)
        }
    }

    /// Format written before v0.9.6: bare `[Double]` arrays with one `savedAt`.
    private struct LegacyHistoryFile: Codable {
        var cpu: [Double]
        var mem: [Double]
        var netDown: [Double]
        var netUp: [Double]
        var disk: [Double]
        var gpu: [Double]
        var savedAt: Date

        func migrated(step: TimeInterval = 2.0) -> MonitorHistorySnapshot {
            func rebuild(_ values: [Double]) -> [MonitorHistoryPoint] {
                let count = values.count
                return values.enumerated().compactMap { index, value in
                    guard value.isFinite else { return nil }
                    let offset = -Double(count - 1 - index) * step
                    return MonitorHistoryPoint(timestamp: savedAt.addingTimeInterval(offset),
                                               value: value)
                }
            }
            return MonitorHistorySnapshot(
                version: MonitorHistorySnapshot.currentVersion,
                cpu: rebuild(cpu),
                mem: rebuild(mem),
                netDown: rebuild(netDown),
                netUp: rebuild(netUp),
                disk: rebuild(disk),
                gpu: rebuild(gpu)
            )
        }
    }
}

/// Shared persistent store for Monitor chart histories.
///
/// Loads saved points immediately on startup, accepts both foreground 2 s
/// Monitor samples and background menu-bar samples, flushes periodically on
/// a serial I/O queue, and writes synchronously before sleep or termination.
@MainActor
public final class MonitorHistoryStore {
    public static let shared = MonitorHistoryStore(fileURL: defaultFileURL)

    /// Not `@Published`: `MonitorViewModel` announces new samples, and a
    /// published value is copied, every series included, on each mutation.
    public private(set) var data: MonitorHistorySnapshot

    private let fileURL: URL?
    private let saveInterval: TimeInterval
    private let ioQueue = DispatchQueue(label: "cleanappcache.monitor.history.io", qos: .utility)
    private var dirty = false
    private var lastSavedAt: Date = .distantPast
    private var sleepObservation: SleepObservation?

    public static var defaultFileURL: URL {
        AppPaths.support.appendingPathComponent("monitor-history.json")
    }

    /// Every save rewrites the whole file, around the clock, so the periodic
    /// one is infrequent. Hiding the Monitor, sleep and quitting save at once;
    /// only a crash can lose the last `saveInterval` seconds.
    public init(fileURL: URL?,
                saveInterval: TimeInterval = 300,
                now: Date = Date(),
                observeLifecycle: Bool = true) {
        self.fileURL = fileURL
        self.saveInterval = saveInterval
        if let fileURL,
           let raw = try? Data(contentsOf: fileURL),
           let loaded = MonitorHistorySnapshot.decode(from: raw, now: now) {
            self.data = loaded
        } else {
            self.data = MonitorHistorySnapshot()
        }

        if observeLifecycle, fileURL != nil {
            let token = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.saveNow() }
            }
            sleepObservation = SleepObservation(token)
        }
    }

    public func recordForeground(cpu: Double?,
                                 mem: Double,
                                 netDown: Double?,
                                 netUp: Double?,
                                 disk: Double?,
                                 gpu: Double?,
                                 at date: Date = Date()) {
        data.recordForeground(cpu: cpu, mem: mem, netDown: netDown,
                              netUp: netUp, disk: disk, gpu: gpu, at: date)
        markDirty(at: date)
    }

    public func recordBackground(cpu: Double?,
                                 mem: Double,
                                 gpu: Double?,
                                 at date: Date = Date()) {
        data.recordBackground(cpu: cpu, mem: mem, gpu: gpu, at: date)
        markDirty(at: date)
    }

    /// Persists asynchronously if new samples arrived since the last save.
    public func saveIfDirty(at now: Date = Date()) {
        guard dirty, let fileURL else { return }
        dirty = false
        lastSavedAt = now
        let snapshot = data
        ioQueue.async {
            Self.write(snapshot, to: fileURL)
        }
    }

    /// Flushes synchronously on the serial I/O queue (used on app quit and
    /// system sleep so pending writes complete before the process exits).
    public func saveNow(at now: Date = Date()) {
        guard let fileURL else { return }
        if dirty {
            dirty = false
            lastSavedAt = now
            let snapshot = data
            ioQueue.sync {
                Self.write(snapshot, to: fileURL)
            }
        } else {
            // Drain any in-flight async write from `saveIfDirty()` before exit.
            drainWrites()
        }
    }

    /// Waits for writes already queued by `saveIfDirty()`.
    func drainWrites() {
        ioQueue.sync {}
    }

    private func markDirty(at now: Date) {
        dirty = true
        if now.timeIntervalSince(lastSavedAt) >= saveInterval {
            saveIfDirty(at: now)
        }
    }

    private nonisolated static func write(_ snapshot: MonitorHistorySnapshot, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        try? encoded.write(to: url, options: .atomic)
    }
}

/// Removes the workspace sleep observer on deallocation without crossing
/// MainActor from `MonitorHistoryStore`'s deinitializer.
private final class SleepObservation {
    private let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) { self.token = token }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(token) }
}
