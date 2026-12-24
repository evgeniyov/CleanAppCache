import Foundation
import SwiftUI
import AppKit

@MainActor
public final class AppsViewModel: ObservableObject {

    @Published public var apps: [InstalledApp] = []
    @Published public var isLoading = false
    @Published public var searchText = ""
    @Published public var selectedApp: InstalledApp?
    @Published public var isUninstalling = false
    @Published public var loadProgress: Double = 0
    /// Whether the user has run a scan yet (drives the idle vs. list state).
    @Published public var hasScanned = false

    private let appManager = AppManager.shared
    typealias ScanProgress = @Sendable (Int, Int, String) -> Void
    private let findApps: @Sendable (@escaping ScanProgress) async -> [InstalledApp]

    public convenience init() {
        self.init(findApps: { await AppManager.shared.findInstalledApps(progress: $0) })
    }

    init(findApps: @escaping @Sendable (@escaping ScanProgress) async -> [InstalledApp]) {
        self.findApps = findApps
    }

    /// Selects the app in Finder (opens its containing folder, highlighted).
    public func revealInFinder(_ app: InstalledApp) {
        NSWorkspace.shared.activateFileViewerSelecting([app.url])
    }

    /// Localized "installed on" date, or "—" when unknown.
    public func installDateText(_ app: InstalledApp) -> String {
        // Shared, cached formatter — building one per row per render cost
        // tens of milliseconds on a list of a few hundred apps.
        Localizer.shared.date(app.installDate)
    }

    /// The running scan. Kept so Cancel stops it for real and so a result
    /// that lands after a newer scan started is dropped instead of replacing
    /// the newer list (and silently clearing the selection made on it).
    private var scanTask: Task<Void, Never>?
    private var scanGeneration = UUID()

    /// Starts loading the app list (used by the Scan / Rescan button).
    public func loadApps() {
        guard !isUninstalling, !isBatchWorking, !isPreparing else { return }
        scanTask?.cancel()
        let generation = UUID()
        scanGeneration = generation
        isLoading = true
        hasScanned = true
        loadProgress = 0

        scanTask = Task { [weak self, findApps] in
            let result = await findApps { [weak self] current, total, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.scanGeneration == generation, self.isLoading else { return }
                    self.loadProgress = max(self.loadProgress, Double(current) / Double(max(total, 1)))
                }
            }
            guard let self, !Task.isCancelled, self.scanGeneration == generation else { return }
            self.apps = result
            // Every InstalledApp gets a fresh UUID per scan, so a surviving
            // selection matches nothing — it kept a phantom bottom bar up,
            // promising deletions the uninstall could never perform.
            self.batchSelection.removeAll()
            self.isLoading = false
            self.loadProgress = 1.0
            self.scanTask = nil
        }
    }

    /// Discards callbacks from the canceled scan as its in-flight work drains.
    public func cancelScan() {
        scanTask?.cancel()
        scanGeneration = UUID()
        scanTask = nil
        if isLoading && apps.isEmpty { hasScanned = false }
        isLoading = false
    }

    // MARK: - Uninstall

    /// An uninstall waiting for the user's confirmation, with the facts the
    /// dialog has to state before anything is deleted.
    public struct PendingUninstall: Identifiable {
        public enum Origin { case list, detail }

        public let id = UUID()
        public let origin: Origin
        public let checks: [AppManager.UninstallCheck]
        let selectedPossibleFiles: Set<UUID>

        var possibleToTrash: [AssociatedFile] {
            checks.filter { $0.sharedWith == nil && $0.app.sharedDataWith == nil }
                .flatMap { $0.app.possibleFiles.filter { selectedPossibleFiles.contains($0.id) } }
        }

        var possibleToKeep: [AssociatedFile] {
            let moving = Set(possibleToTrash.map(\.id))
            return apps.flatMap { $0.possibleFiles.filter { !moving.contains($0.id) } }
        }

        public var apps: [InstalledApp] { checks.map(\.app) }
        public var totalBytes: UInt64 { apps.reduce(0) { $0 + $1.totalSize } }
        public var needsAdmin: [InstalledApp] { checks.filter(\.needsAdmin).map(\.app) }
        public var running: [InstalledApp] { checks.filter(\.isRunning).map(\.app) }
        var agentsToTurnOff: [StartupItem] { checks.flatMap(\.agentsToTurnOff) }
        var daemons: [StartupItem] { checks.flatMap(\.daemons) }
        /// Apps whose associated files stay because another copy uses them.
        public var sharedData: [InstalledApp] {
            checks.filter { $0.sharedWith != nil || $0.app.sharedDataWith != nil }.map(\.app)
        }
    }

    @Published public var pendingUninstall: PendingUninstall?
    /// True while the pre-uninstall check runs — it walks each bundle, which
    /// takes a moment for a large one.
    @Published public var isPreparing = false

    /// Checks `targets` and then asks for confirmation through
    /// `pendingUninstall`.
    public func prepareUninstall(_ targets: [InstalledApp], from origin: PendingUninstall.Origin,
                                 selectedPossibleFiles: Set<UUID> = []) {
        guard !targets.isEmpty, !isPreparing, !isUninstalling, !isBatchWorking else { return }
        isPreparing = true
        Task {
            let checks = await appManager.check(targets)
            self.isPreparing = false
            self.pendingUninstall = PendingUninstall(origin: origin, checks: checks,
                                                      selectedPossibleFiles: selectedPossibleFiles)
        }
    }

    /// The confirmation's explanatory text: permanence first, then only the
    /// facts that apply — a password prompt, apps that will be quit, data
    /// that stays.
    public func confirmationMessage(for pending: PendingUninstall) -> String {
        let loc = Localizer.shared
        var parts: [String] = []
        if pending.apps.count == 1, let app = pending.apps.first {
            parts.append(loc.f("apps.confirmMsgFmt", app.name,
                               Fmt.plural("plural.files", app.associatedFiles.count)))
        } else {
            parts.append(loc.s("apps.batchConfirmMsg"))
        }
        parts.append(loc.s("apps.sharedContainersKept"))
        if !pending.needsAdmin.isEmpty {
            parts.append(loc.f("apps.confirmAdminFmt", Self.names(pending.needsAdmin)))
        }
        if !pending.agentsToTurnOff.isEmpty {
            parts.append(loc.f("apps.confirmAgentsFmt", Self.labels(pending.agentsToTurnOff)))
        }
        if !pending.daemons.isEmpty {
            parts.append(loc.f("apps.confirmDaemonsFmt", Self.labels(pending.daemons)))
        }
        if !pending.running.isEmpty {
            parts.append(loc.f("apps.confirmQuitFmt", Self.names(pending.running)))
        }
        if !pending.sharedData.isEmpty {
            parts.append(loc.f("apps.confirmSharedFmt", Self.names(pending.sharedData)))
        }
        let moving = pending.possibleToTrash
        if !moving.isEmpty {
            let bytes = moving.reduce(UInt64(0)) { $0 + $1.size }
            parts.append(loc.f("apps.possibleConfirmTrashFmt", bytes == 0 ? Fmt.zeroBytes : Fmt.bytes(bytes),
                               moving.map { $0.url.path }.joined(separator: "\n")))
        }
        let keeping = pending.possibleToKeep
        if !keeping.isEmpty {
            let bytes = keeping.reduce(UInt64(0)) { $0 + $1.size }
            parts.append(loc.f("apps.possibleConfirmKeepFmt", Fmt.plural("plural.folders", keeping.count),
                               bytes == 0 ? Fmt.zeroBytes : Fmt.bytes(bytes)))
        }
        return parts.joined(separator: "\n\n")
    }

    private static func names(_ apps: [InstalledApp]) -> String {
        apps.map { "«\($0.name)»" }.joined(separator: ", ")
    }

    private static func labels(_ jobs: [StartupItem]) -> String {
        jobs.map(\.label).joined(separator: ", ")
    }

    /// Runs the confirmed uninstall and reports it in one summary.
    public func confirmUninstall(_ pending: PendingUninstall) async {
        pendingUninstall = nil
        let targets = pending.apps
        guard !targets.isEmpty, !isUninstalling, !isBatchWorking else { return }
        isUninstalling = true
        isBatchWorking = true
        let loc = Localizer.shared

        let results = await appManager.uninstall(
            targets, adminPrompt: loc.f("apps.adminPromptFmt",
                              Self.names(pending.needsAdmin.isEmpty ? targets : pending.needsAdmin)),
            selectedPossibleFiles: Set(pending.possibleToTrash.map(\.id)),
            confirmedAgents: pending.agentsToTurnOff)

        var removedApps: [InstalledApp] = []
        var freed: UInt64 = 0
        var removedItems = 0
        var bundleFailures: [URL] = []
        var bundleObstacles: [URL: RemovalObstacle] = [:]
        var assocFailures: [URL] = []
        var assocObstacles: [URL: RemovalObstacle] = [:]
        var stillRunning: [InstalledApp] = []
        var runningInBackground: [InstalledApp] = []
        var changedApps: [InstalledApp] = []
        var cancelled: [InstalledApp] = []
        var blocked = 0

        for r in results {
            freed += r.freedBytes
            removedItems += r.associatedRemoved + (r.bundleRemoved ? 1 : 0)
            assocFailures += r.associatedFailed
            for url in r.associatedFailed { assocObstacles[url] = r.associatedObstacles[url] }
            if r.bundleRemoved {
                removedApps.append(r.app)
            } else if r.bundleChanged {
                changedApps.append(r.app)
            } else if r.stillRunning {
                if r.runningInBackground { runningInBackground.append(r.app) } else { stillRunning.append(r.app) }
            } else if r.bundleBlocked {
                blocked += 1
            } else if r.escalation == .cancelled {
                cancelled.append(r.app)
            } else {
                bundleFailures.append(r.app.url)
                bundleObstacles[r.app.url] = r.bundleObstacle ?? .other
            }
        }

        let removedIDs = Set(removedApps.map(\.url))
        apps.removeAll { removedIDs.contains($0.url) }
        batchSelection.subtract(removedApps.map(\.id))
        let trashResults = results.compactMap(\.possibleTrash)
        let trashed = trashResults.flatMap(\.trashed)
        var record: UUID?
        if !removedApps.isEmpty {
            await StorageManager.shared.invalidate(
                deleted: removedApps.flatMap { [$0.url] + $0.associatedFiles.map(\.url) }
                    + trashed.map(\.original))
            record = CleanupHistory.shared.log(.uninstaller, items: removedItems + trashed.count,
                                               freedBytes: freed,
                                               trashedBytes: trashResults.reduce(0) { $0 + $1.freedBytes })
        }
        isUninstalling = false
        isBatchWorking = false
        if let open = selectedApp, removedIDs.contains(open.url) { selectedApp = nil }

        let freedText = Fmt.bytes(Int64(freed))
        if removedApps.count == 1, results.count == 1, let app = removedApps.first {
            ToastCenter.shared.success(loc.f("apps.uninstalledFmt", app.name), loc.f("apps.freedFmt", freedText))
        } else if !removedApps.isEmpty {
            ToastCenter.shared.success(loc.f("apps.batchDoneFmt", Fmt.plural("plural.apps", removedApps.count), freedText))
        }
        if !stillRunning.isEmpty {
            ToastCenter.shared.show(Toast(
                style: .warning,
                title: loc.f("apps.stillRunningFmt", Self.names(stillRunning)),
                message: loc.s("apps.stillRunningHint"),
                duration: 10
            ))
        }
        if !runningInBackground.isEmpty {
            ToastCenter.shared.show(Toast(
                style: .warning,
                title: loc.f("apps.backgroundRunningFmt", Self.names(runningInBackground)),
                message: loc.s("apps.backgroundRunningHint"),
                duration: 10
            ))
        }
        let leftOff = results.flatMap(\.agentsLeftOff)
        if !leftOff.isEmpty {
            ToastCenter.shared.show(Toast(
                style: .warning,
                title: loc.f("apps.agentsLeftOffFmt", Self.labels(leftOff)),
                message: loc.s("apps.agentsLeftOffHint"),
                duration: 12
            ))
        }
        if !changedApps.isEmpty {
            ToastCenter.shared.show(Toast(
                style: .warning,
                title: loc.f("apps.changedSinceScanFmt", Self.names(changedApps)),
                message: loc.s("apps.rescanBeforeRemoval"),
                duration: 12
            ))
        }
        if !cancelled.isEmpty {
            ToastCenter.shared.show(Toast(
                style: .warning,
                title: loc.f("apps.adminCancelledFmt", Self.names(cancelled)),
                message: loc.s("apps.adminCancelledHint"),
                duration: 10
            ))
        }
        if blocked > 0 {
            ToastCenter.shared.error(loc.f("guard.blockedFmt", Fmt.plural("plural.protectedPaths", blocked)))
        }
        RemovalReport.present(failed: bundleFailures, obstacles: bundleObstacles,
                              escalation: nil, permanent: true)
        RemovalReport.present(failed: assocFailures, obstacles: assocObstacles,
                              escalation: nil, permanent: true)
        for result in trashResults {
            TrashService.presentToast(result) { [record] in
                TrashService.presentRestore(TrashService.restore(result.trashed, recordingUndoOf: record))
            }
        }
    }

    // MARK: - Batch selection

    @Published public var batchSelection: Set<UUID> = []
    @Published public var isBatchWorking = false

    public func toggleBatch(_ app: InstalledApp) {
        if batchSelection.contains(app.id) { batchSelection.remove(app.id) }
        else { batchSelection.insert(app.id) }
    }

    public var batchApps: [InstalledApp] { apps.filter { batchSelection.contains($0.id) } }
    public var batchSize: UInt64 { batchApps.reduce(0) { $0 + $1.totalSize } }
    public var formattedBatchSize: String {
        Fmt.bytes(Int64(batchSize))
    }
}
