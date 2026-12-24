import SwiftUI

// MARK: - Overview
//
// Landing screen for the 5-hub layout: four live KPI cards, the disk
// distribution bar, quick actions into the main cleanup workflows, and recent
// cleanup history. Avoids waking `MonitorViewModel` until the user opens it.

public struct OverviewView: View {
    @EnvironmentObject private var loc: Localizer
    @ObservedObject private var appState = AppState.shared
    @ObservedObject private var storage = AppState.shared.storageViewModel
    @ObservedObject private var dashboard = AppState.shared.dashboardViewModel
    @ObservedObject private var systemData = AppState.shared.systemDataViewModel
    @ObservedObject private var security = AppState.shared.securityViewModel
    @ObservedObject private var developer = AppState.shared.developerViewModel
    @ObservedObject private var leftovers = AppState.shared.leftoversViewModel
    @ObservedObject private var history = CleanupHistory.shared

    @State private var showsStorageChanges = false

    public init() {}

    public var body: some View {
        ScreenBody {
            ScreenHeader(title: loc.s("hub.overview"), subtitle: subtitle) {
                HStack(spacing: 8) {
                    Button(loc.s("storage.changes.title")) { showsStorageChanges = true }
                        .buttonStyle(.secondaryAction)
                    Button(loc.s("overview.quickScan")) { runQuickScan() }
                        .buttonStyle(.primaryAction)
                        .disabled(dashboard.isScanning && systemData.isScanning)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: Metric.blockGap) {
                    metricCards
                    distributionCard
                    bottomGrid
                }
                .padding(.bottom, 4)
            }
        }
        .background(Palette.background)
        .onAppear {
            storage.loadStorageInfoIfNeeded()
            if !dashboard.isScanning && dashboard.scanResult == nil { dashboard.startScan() }
            if !systemData.hasScanned { systemData.scan() }
        }
        .task { await FreeSpaceHistory.shared.capture() }
        .sheet(isPresented: $showsStorageChanges) {
            StorageChangesView(makeBrowser: storage.makeDetailBrowser).environmentObject(loc)
        }
    }

    // MARK: Header & KPIs

    private var subtitle: String? {
        guard let info = storage.storageInfo else { return nil }
        let fs = StorageInfo.fileSystemName
        if fs.isEmpty {
            return "\(StorageInfo.volumeName) · \(info.formattedTotal)"
        }
        return "\(StorageInfo.volumeName) · \(fs) · \(info.formattedTotal)"
    }

    private var metricCards: some View {
        HStack(spacing: Metric.cardGap) {
            MetricCard(caption: loc.s("storage.card.free"),
                       value: freeValue,
                       action: { appState.open(.storage) })

            MetricCard(caption: loc.s("storage.card.cleanable"),
                       value: cleanableValue,
                       emphasised: true,
                       action: { appState.open(.smartCleanup) })

            MetricCard(caption: loc.s("storage.card.snapshots"),
                       value: snapshotsValue,
                       action: { appState.open(.systemData) })

            MetricCard(caption: loc.s("nav.security"),
                       value: securityValue,
                       action: { appState.open(.security) })
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var loadingMetric: Fmt.Value {
        Fmt.Value(number: loc.s("storage.summaryLoading"), unit: nil)
    }

    private var freeValue: Fmt.Value {
        guard let info = storage.storageInfo else { return loadingMetric }
        return Fmt.size(info.freeBytes)
    }

    private var cleanableValue: Fmt.Value {
        if dashboard.isScanning { return loadingMetric }
        guard dashboard.scanResult != nil else {
            return Fmt.Value(number: Fmt.none, unit: nil)
        }
        return Fmt.size(dashboard.cleanableItems.reduce(0) { $0 &+ $1.size })
    }

    private var snapshotsValue: Fmt.Value {
        if systemData.isScanning || !systemData.hasScanned { return loadingMetric }
        guard !systemData.snapshotsUnreadable else { return Fmt.Value(number: Fmt.none, unit: nil) }
        return Fmt.Value(number: Fmt.count(systemData.snapshots.count), unit: loc.s("storage.snapshotsUnit"))
    }

    private var securityValue: Fmt.Value {
        if security.isRunning { return loadingMetric }
        guard security.hasRun, security.checks.contains(where: { $0.status != .unknown }) else {
            return Fmt.Value(number: Fmt.none, unit: nil)
        }
        return Fmt.Value(number: String(security.score), unit: "/ 100")
    }

    // MARK: Distribution card

    private var distributionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(loc.s("storage.distribution"))
                    .font(Typo.cardTitle)
                    .foregroundStyle(Palette.textPrimary)
                if let info = storage.storageInfo {
                    Text(Fmt.bytesPair(info.usedBytes, info.totalBytes))
                        .font(Typo.numeric(12, weight: .regular))
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: 8)
                Button(loc.s("overview.openStorage")) { appState.open(.storage) }
                    .buttonStyle(.secondaryAction(height: Metric.tapTarget))
            }

            if let info = storage.storageInfo {
                StorageBar(segments: segments(info), total: info.totalBytes) { _ in
                    appState.open(.storage)
                }
            } else {
                GaugeBar(fraction: 0, height: 14)
            }

            if storage.isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(loc.s("storage.measuringDistribution"))
                        .font(Typo.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
            } else if !topCategories.isEmpty {
                HStack(spacing: 14) {
                    ForEach(topCategories) { row in
                        HStack(spacing: 5) {
                            CategorySwatch(color: row.category.color, size: 8)
                            Text(loc.name(row.name))
                                .font(Typo.footnote)
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                            Text(row.formattedSize)
                                .font(Typo.numeric(11, weight: .regular))
                                .foregroundStyle(Palette.textTertiary)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .card()
    }

    private var breakdownRows: [StorageBreakdown] {
        storage.breakdown.filter { $0.bytes > 0 || !$0.sizeKnown || $0.isPartial }
            .sorted { $0.bytes > $1.bytes }
    }

    private var topCategories: [StorageBreakdown] {
        Array(breakdownRows.filter { !$0.isResidual && $0.sizeKnown }.prefix(5))
    }

    private func segments(_ info: StorageInfo) -> [StorageBarSegment] {
        let rows = breakdownRows
        let reconciled = !storage.isLoading && !rows.isEmpty && !rows.contains { !$0.reconciled }
        var segs = (reconciled ? rows : []).map { item in
            StorageBarSegment(
                name: loc.name(item.name),
                bytes: item.bytes,
                color: item.category.color,
                breakdownID: item.id
            )
        }
        if !reconciled {
            segs.append(StorageBarSegment(name: loc.s("storage.card.used"), bytes: info.usedBytes,
                                          color: StorageCategory.other.color))
        }
        if info.freeBytes > 0 {
            segs.append(StorageBarSegment(
                name: loc.s("storage.freeSegment"),
                bytes: info.freeBytes,
                color: Palette.freeSegment,
                isFree: true
            ))
        }
        return segs
    }

    // MARK: Bottom two-column grid

    private var bottomGrid: some View {
        HStack(alignment: .top, spacing: Metric.cardGap) {
            actionsCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            recentHistoryCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actionsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(title: loc.s("overview.actions.title"))
            VStack(spacing: 0) {
                actionRow(icon: "sparkles",
                          color: Palette.accent,
                          title: loc.s("nav.cleanup"),
                          detail: loc.s("overview.action.cleanup"),
                          metric: dashboard.scanResult?.formattedTotalSize) {
                    appState.open(.smartCleanup)
                }
                divider
                actionRow(icon: "hammer.fill",
                          color: StorageCategory.developer.color,
                          title: loc.s("nav.developer"),
                          detail: loc.s("overview.action.developer"),
                          metric: developer.hasScanned ? developer.formattedTotalSize : nil) {
                    appState.open(.developer)
                }
                divider
                actionRow(icon: "doc.text.magnifyingglass",
                          color: StorageCategory.pictures.color,
                          title: loc.s("nav.largeFiles"),
                          detail: loc.s("overview.action.largeFiles"),
                          metric: nil) {
                    appState.open(.largeFiles)
                }
                divider
                actionRow(icon: "square.stack.3d.up.fill",
                          color: StorageCategory.applications.color,
                          title: loc.s("nav.apps"),
                          detail: loc.s("overview.action.apps"),
                          metric: leftovers.hasScanned && leftovers.totalBytes > 0 ? leftovers.formattedTotal : nil) {
                    appState.open(.apps)
                }
                divider
                actionRow(icon: "gauge.with.dots.needle.33percent",
                          color: StorageCategory.systemData.color,
                          title: loc.s("nav.monitor"),
                          detail: loc.s("overview.action.monitor"),
                          metric: nil) {
                    appState.open(.monitor)
                }
            }
            .padding(.vertical, 4)
        }
        .card()
    }

    private func actionRow(icon: String, color: Color, title: String, detail: String,
                           metric: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(color.opacity(0.12))
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Typo.bodyStrong)
                        .foregroundStyle(Palette.textPrimary)
                    Text(detail)
                        .font(Typo.footnote)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if let metric {
                    Text(metric)
                        .font(Typo.numeric(12, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Metric.inset)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var recentHistoryCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(title: loc.s("overview.recent.title")) {
                Button(loc.s("overview.viewHistory")) { appState.open(.history) }
                    .buttonStyle(.secondaryAction(height: Metric.tapTarget))
            }

            if history.records.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(loc.s("history.emptyTitle"))
                        .font(Typo.bodyStrong)
                        .foregroundStyle(Palette.textPrimary)
                    Text(loc.s("history.emptyDesc"))
                        .font(Typo.secondary)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(loc.s("history.openCleanup")) { appState.open(.smartCleanup) }
                        .buttonStyle(.secondaryAction)
                        .padding(.top, 4)
                }
                .padding(Metric.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(history.records.prefix(5).enumerated()), id: \.element.id) { index, record in
                        if index > 0 { divider }
                        HStack(spacing: 10) {
                            CategorySwatch(color: record.source.sectionColor, size: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.title)
                                    .font(Typo.body)
                                    .foregroundStyle(Palette.textPrimary)
                                Text(loc.dateTime(record.date))
                                    .font(Typo.footnote)
                                    .foregroundStyle(Palette.textTertiary)
                            }
                            Spacer(minLength: 8)
                            Text(recordAmount(record))
                                .font(Typo.numeric(12, weight: .medium))
                                .foregroundStyle(record.freedBytes > 0 ? Palette.successText : Palette.textSecondary)
                        }
                        .padding(.horizontal, Metric.inset)
                        .padding(.vertical, 10)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .card()
    }

    private var divider: some View {
        Rectangle()
            .fill(Palette.rowDivider)
            .frame(height: 1)
            .padding(.horizontal, Metric.inset)
    }

    private func recordAmount(_ record: CleanupRecord) -> String {
        if record.source == .snapshots { return record.snapshotOutcome }
        if record.freedBytes > 0 {
            return loc.f("outcome.freedFmt", Fmt.bytes(record.freedBytes))
        }
        if record.trashedBytes > 0 {
            return loc.f("outcome.trashedFmt", Fmt.bytes(record.trashedBytes))
        }
        return Fmt.plural("plural.items", record.itemCount)
    }

    // MARK: Actions

    private func runQuickScan() {
        if !storage.isLoading { storage.reloadStorageInfo() }
        if !dashboard.isScanning { dashboard.startScan() }
        if !systemData.isScanning { systemData.scan() }
        if !security.isRunning { security.run() }
    }
}
