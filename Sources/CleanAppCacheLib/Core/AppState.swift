import Foundation
import SwiftUI

/// Global app state that survives tab switches
@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()
    
    @Published public var dashboardViewModel  = DashboardViewModel()
    @Published public var appsViewModel       = AppsViewModel()
    @Published public var storageViewModel    = StorageViewModel()
    /// Built on the first visit to Monitor rather than at launch: its init
    /// reads the machine facts and the saved graphs, work the app has no use
    /// for until that screen opens. Never replaced, so nothing needs
    /// `@Published` to announce a new instance.
    public private(set) lazy var monitorViewModel = MonitorViewModel()
    @Published public var startupViewModel    = StartupViewModel()
    @Published public var leftoversViewModel  = LeftoversViewModel()
    @Published public var privacyViewModel    = PrivacyViewModel()
    @Published public var systemJunkViewModel = SystemJunkViewModel()
    @Published public var securityViewModel   = SecurityViewModel()
    @Published public var systemDataViewModel = SystemDataViewModel()
    @Published public var orphansViewModel    = OrphansViewModel()
    // These three live here rather than as `@StateObject` inside their views:
    // leaving the tab tears a view down and would throw away the scan with it,
    // bringing the user back to an empty screen and a search to re-run.
    @Published public var developerViewModel  = DeveloperViewModel()
    @Published public var largeFilesViewModel = LargeFilesViewModel()
    @Published public var duplicatesViewModel = DuplicatesViewModel()

    /// Active screen. Hubs group related screens under one sidebar entry while
    /// preserving direct navigation to every individual destination.
    @Published public var screen: Screen = Screen.initial
    private var lastScreenByHub: [NavHub: Screen] = [:]

    /// Show a specific screen and remember it as its hub's active tab.
    public func open(_ screen: Screen) {
        self.screen = screen
        if let hub = screen.hub {
            lastScreenByHub[hub] = screen
        }
    }

    /// Open a top-level hub, restoring its last visited tab or returning to its
    /// primary screen when already inside that hub.
    public func open(hub: NavHub) {
        if screen.hub == hub {
            let primary = hub.primaryScreen
            screen = primary
            lastScreenByHub[hub] = primary
        } else {
            let target = lastScreenByHub[hub] ?? hub.primaryScreen
            screen = target
            lastScreenByHub[hub] = target
        }
    }

    private init() {
        if let hub = screen.hub {
            lastScreenByHub[hub] = screen
        }
    }
}
