import SwiftUI
import AppKit

// MARK: - Root (injects localization + reactive locale)

public struct RootView: View {
    @StateObject private var loc = Localizer.shared
    @StateObject private var themeManager = ThemeManager.shared

    public init() {}

    public var body: some View {
        ContentView()
            .environmentObject(loc)
            .environmentObject(themeManager)
            .environment(\.locale, loc.locale)
            .tint(themeManager.theme.accent)
            .preferredColorScheme(themeManager.theme.colorScheme)
    }
}

// MARK: - Navigation model
//
// Five top-level hubs in the sidebar, with an in-hub segmented bar switching
// between related screens. Settings stays anchored in the sidebar footer.

public enum NavHub: String, CaseIterable, Identifiable, Sendable {
    case overview, storage, cleanup, apps, system

    public var id: String { rawValue }

    public var titleKey: String { "hub.\(rawValue)" }

    public var icon: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .storage:  return "internaldrive.fill"
        case .cleanup:  return "sparkles"
        case .apps:     return "square.stack.3d.up.fill"
        case .system:   return "gauge.with.dots.needle.33percent"
        }
    }

    public var screens: [Screen] {
        switch self {
        case .overview: return [.overview]
        case .storage:  return [.storage, .systemData, .largeFiles, .duplicates]
        case .cleanup:  return [.smartCleanup, .systemJunk, .developer, .privacy]
        case .apps:     return [.apps, .leftovers, .orphans, .startup]
        case .system:   return [.monitor, .security, .history]
        }
    }

    public var primaryScreen: Screen {
        switch self {
        case .overview: return .overview
        case .storage:  return .storage
        case .cleanup:  return .smartCleanup
        case .apps:     return .apps
        case .system:   return .monitor
        }
    }
}

public enum Screen: String, CaseIterable, Identifiable, Sendable {
    // Overview
    case overview
    // Storage hub
    case storage, systemData, largeFiles, duplicates
    // Cleanup hub
    case smartCleanup, systemJunk, developer, privacy
    // Apps hub
    case apps, leftovers, orphans, startup
    // System hub
    case monitor, security, history
    /// Reached from the sidebar footer, not from a hub.
    case settings

    public var id: String { rawValue }

    public var hub: NavHub? {
        switch self {
        case .overview:
            return .overview
        case .storage, .systemData, .largeFiles, .duplicates:
            return .storage
        case .smartCleanup, .systemJunk, .developer, .privacy:
            return .cleanup
        case .apps, .leftovers, .orphans, .startup:
            return .apps
        case .monitor, .security, .history:
            return .system
        case .settings:
            return nil
        }
    }

    public var titleKey: String {
        switch self {
        case .overview:     return "hub.overview"
        case .storage:      return "hub.storage.breakdown"
        case .systemData:   return "nav.systemData"
        case .largeFiles:   return "nav.largeFiles"
        case .duplicates:   return "nav.duplicates"
        case .smartCleanup: return "nav.cleanup"
        case .systemJunk:   return "nav.systemJunk"
        case .developer:    return "nav.developer"
        case .privacy:      return "nav.privacy"
        case .apps:         return "nav.apps"
        case .leftovers:    return "nav.leftovers"
        case .orphans:      return "nav.orphans"
        case .startup:      return "nav.startup"
        case .monitor:      return "nav.monitor"
        case .security:     return "nav.security"
        case .history:      return "history.show"
        case .settings:     return "settings.title"
        }
    }

    /// The app opens on Overview, and so does the menu-bar "Open" command.
    /// Overridable via CAC_INITIAL_SCREEN for testing and screenshots.
    static var initial: Screen {
        if let raw = ProcessInfo.processInfo.environment["CAC_INITIAL_SCREEN"],
           let screen = Screen(rawValue: raw) {
            return screen
        }
        return .overview
    }
}

// MARK: - ContentView

public struct ContentView: View {
    @EnvironmentObject private var loc: Localizer
    @EnvironmentObject private var themeManager: ThemeManager
    @StateObject private var appState = AppState.shared
    @ObservedObject private var storage = AppState.shared.storageViewModel
    @State private var showFDABanner = false
    /// CAC_HIDE_FDA_BANNER hides the banner for screenshots taken on a Mac
    /// without Full Disk Access; otherwise it shows whenever access is missing.
    private static let hidesAccessBanner = ProcessInfo.processInfo.environment["CAC_HIDE_FDA_BANNER"] != nil
    @AppStorage("app.onboarded") private var onboarded = false

    public init() {}

    // Custom split layout (plain HStack) instead of NavigationSplitView — this
    // avoids the unified-toolbar safe-area issues that caused content to slide
    // under the title bar, and works identically on macOS 13 through 27.
    public var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: Metric.sidebar)

            Rectangle().fill(Palette.borderStrong).frame(width: 1)

            VStack(spacing: 0) {
                if let hub = appState.screen.hub, hub.screens.count > 1 {
                    hubTabBar(hub)
                }
                if showFDABanner {
                    FullDiskAccessBanner {
                        withAnimation(Motion.content) { showFDABanner = false }
                    }
                    .padding(.horizontal, Metric.gutter)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                detail
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // The content area owns the horizontal budget and never lets a
            // wide table push the window out.
            .frame(minWidth: 0)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background.ignoresSafeArea())
        .overlay { ToastOverlay() }
        .sheet(isPresented: Binding(
            get: { !onboarded },
            set: { if !$0 { onboarded = true } }
        )) {
            OnboardingView { onboarded = true }
                .environmentObject(loc)
        }
        .task {
            showFDABanner = !FullDiskAccess.isGranted() && !Self.hidesAccessBanner
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            let granted = FullDiskAccess.isGranted()
            withAnimation(Motion.content) { showFDABanner = !granted && !Self.hidesAccessBanner }
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            identityHeader

            VStack(spacing: 4) {
                ForEach(Array(NavHub.allCases.enumerated()), id: \.element) { index, hub in
                    let isSelected = appState.screen.hub == hub
                    SidebarItemRow(title: loc.s(hub.titleKey),
                                   icon: hub.icon,
                                   isSelected: isSelected) {
                        appState.open(hub: hub)
                    } badge: {
                        hubCounter(for: hub, isSelected: isSelected)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 0)

            sidebarFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.sidebarBackground.ignoresSafeArea())
    }

    /// The app monogram at 20pt beside the name.
    private var identityHeader: some View {
        HStack(spacing: 10) {
            Monogram(size: 20)
            Text(loc.s("app.name"))
                .font(.system(size: 14, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.top, 18)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    /// Disk gauge and the Settings row.
    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let info = storage.storageInfo {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(loc.s("sidebar.disk"))
                        .font(Typo.secondary)
                        .foregroundStyle(Palette.textSecondary)
                    Spacer(minLength: 4)
                    Text(Fmt.percent(info.usedPercent * 100, decimals: 0))
                        .font(Typo.numeric(12))
                        .foregroundStyle(Palette.textPrimary)
                }

                GaugeBar(fraction: info.usedPercent, height: 6)

                Text(diskFigure(info))
                    .font(Typo.numeric(11, weight: .regular))
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }

            SidebarItemRow(title: loc.s("settings.title"),
                           icon: "gearshape.fill",
                           isSelected: appState.screen == .settings,
                           rowHeight: Metric.sidebarSettingsRow) {
                appState.open(.settings)
            }
            .padding(.top, 4)
        }
        .padding(.top, 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
        .overlay(alignment: .top) {
            Rectangle().fill(Palette.borderStrong.opacity(0.65)).frame(height: 1)
        }
    }

    /// "379.4 / 500.3 GB" — one unit, printed once, at the end.
    private func diskFigure(_ info: StorageInfo) -> String {
        Fmt.bytesPair(info.usedBytes, info.totalBytes)
    }

    // MARK: Hub sub-navigation bar

    private func hubTabBar(_ hub: NavHub) -> some View {
        let selection = Binding<Screen>(
            get: { appState.screen },
            set: { appState.open($0) }
        )
        let options = hub.screens.map { screen in
            SegmentOption(value: screen, label: loc.s(screen.titleKey))
        }
        return HStack(spacing: 12) {
            SegmentedControl(selection: selection, options: options, height: 30)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metric.gutter)
        .frame(height: 46)
        .background(Palette.surfaceRaised)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.borderHairline).frame(height: 1)
        }
    }

    // MARK: Hub counters

    @ViewBuilder
    private func hubCounter(for hub: NavHub, isSelected: Bool) -> some View {
        switch hub {
        case .overview:
            SidebarCounter(vm: appState.storageViewModel, isSelected: isSelected) { (vm: StorageViewModel) -> String? in
                vm.storageInfo?.formattedFree
            }
        case .storage:
            SidebarCounter(vm: appState.storageViewModel, isSelected: isSelected) { (vm: StorageViewModel) -> String? in
                guard let info = vm.storageInfo else { return nil }
                return Fmt.percent(info.usedPercent * 100, decimals: 0)
            }
        case .cleanup:
            SidebarCounter(vm: appState.dashboardViewModel, isSelected: isSelected) { (vm: DashboardViewModel) -> String? in
                vm.scanResult?.formattedTotalSize
            }
        case .apps:
            SidebarCounter(vm: appState.appsViewModel, isSelected: isSelected) { (vm: AppsViewModel) -> String? in
                vm.hasScanned ? String(vm.apps.count) : nil
            }
        case .system:
            SidebarCounter(vm: appState.securityViewModel, isSelected: isSelected) { (vm: SecurityViewModel) -> String? in
                guard vm.hasRun, !vm.isRunning, vm.checks.contains(where: { $0.status != .unknown }) else { return nil }
                return String(vm.score)
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        Group {
            switch appState.screen {
            case .overview:     OverviewView()
            case .storage:      StorageView().environmentObject(appState.storageViewModel)
            case .systemData:   SystemDataView().environmentObject(appState.systemDataViewModel)
            case .monitor:      MonitorView().environmentObject(appState.monitorViewModel)
            case .history:      HistoryPane()
            case .security:     SecurityView().environmentObject(appState.securityViewModel)
            case .smartCleanup: DashboardView().environmentObject(appState.dashboardViewModel)
            case .systemJunk:   SystemJunkView().environmentObject(appState.systemJunkViewModel)
            case .developer:    DeveloperView().environmentObject(appState.developerViewModel)
            case .privacy:      PrivacyView().environmentObject(appState.privacyViewModel)
            case .largeFiles:   LargeFilesView().environmentObject(appState.largeFilesViewModel)
            case .duplicates:   DuplicatesView().environmentObject(appState.duplicatesViewModel)
            case .apps:         AppsView().environmentObject(appState.appsViewModel)
            case .leftovers:    LeftoversView().environmentObject(appState.leftoversViewModel)
            case .orphans:      OrphansView().environmentObject(appState.orphansViewModel)
            case .startup:      StartupView().environmentObject(appState.startupViewModel)
            case .settings:     SettingsView()
            }
        }
        // `appState` is injected once, around the switch. Attached to each case
        // separately, one case can miss it, and opening that screen crashes on
        // `EnvironmentObject.error()` — a missing injection is a trap, not a
        // compile error.
        .environmentObject(appState)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .id(appState.screen)
        .transition(.opacity)
        .animation(Motion.tabSwitch, value: appState.screen)
    }
}
