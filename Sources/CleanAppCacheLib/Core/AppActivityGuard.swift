import Foundation
import AppKit

/// Conservative preflight: a closed window is not evidence that an app or build stopped.
enum AppActivityGuard {
    static func cacheIsInUse(_ url: URL) -> Bool {
        !runningCacheOwners(for: url).isEmpty || electronDataIsLocked(url)
    }

    /// Chromium locks its Local Storage database while the app runs, whatever
    /// the app is called. Reading the lock changes nothing. A lock that cannot
    /// be read counts as held.
    static func electronDataIsLocked(_ cache: URL) -> Bool {
        guard Scanner.electronCacheNames.contains(cache.lastPathComponent) else { return false }
        let lock = cache.deletingLastPathComponent().appendingPathComponent("Local Storage/leveldb/LOCK")
        let descriptor = open(lock.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return errno != ENOENT }
        defer { close(descriptor) }
        var request = flock()
        request.l_type = Int16(F_WRLCK)
        request.l_whence = Int16(SEEK_SET)
        return fcntl(descriptor, F_GETLK, &request) != 0 || request.l_type != Int16(F_UNLCK)
    }

    /// The Application Support folder of an Electron cache, lowercased.
    private static func electronFolder(for url: URL, home: URL) -> String? {
        let root = home.path + "/Library/Application Support/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root) else { return nil }
        let parts = path.dropFirst(root.count).split(separator: "/").map(String.init)
        guard parts.count > 1, Scanner.electronCacheNames.contains(parts[1]) else { return nil }
        return parts[0].lowercased()
    }

    static func runningCacheOwners(for url: URL) -> [NSRunningApplication] {
        let owners = cacheOwners(for: url)
        guard !owners.isEmpty else { return [] }
        let folder = electronFolder(for: url, home: FileManager.default.homeDirectoryForCurrentUser)
        return NSWorkspace.shared.runningApplications.filter { app in
            guard !app.isTerminated else { return false }
            // Electron names the data folder after the app, not its bundle ID.
            if let folder, [app.localizedName, app.executableURL?.lastPathComponent,
                            app.bundleURL?.deletingPathExtension().lastPathComponent]
                .contains(where: { $0?.lowercased() == folder }) { return true }
            guard let id = app.bundleIdentifier?.lowercased() else { return false }
            return owners.contains { owner in
                id == owner || id.hasPrefix(owner + ".") || owner.hasPrefix(id + ".")
            }
        }
    }

    /// Vendor folders contain unrelated applications; ownership follows the product.
    static func cacheOwners(for url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Set<String> {
        if let folder = electronFolder(for: url, home: home) {
            // Apps whose data folder carries neither their name nor their ID.
            let aliases = ["yandexmusic": "ru.yandex.desktop.music", "kimi-desktop": "com.moonshot.kimichat",
                           "codex": "com.openai.codex"]
            return [aliases[folder] ?? folder]
        }
        let roots = [home.path + "/Library/Caches/", home.path + "/Library/Logs/"]
        let path = url.standardizedFileURL.path
        guard let root = roots.first(where: { path.hasPrefix($0) }) else { return [] }
        let parts = path.dropFirst(root.count).split(separator: "/").map { $0.lowercased() }
        guard let entry = parts.first else { return [] }
        if entry == "google" {
            guard parts.count > 1 else { return ["com.google"] }
            if parts[1].hasPrefix("androidstudio") { return ["com.google.android.studio"] }
            switch parts[1] {
            case "chrome": return ["com.google.chrome"]
            case "chrome beta": return ["com.google.chrome.beta"]
            case "chrome canary": return ["com.google.chrome.canary"]
            case "chrome dev": return ["com.google.chrome.dev"]
            default: return ["com.google"]
            }
        }
        if entry == "yandex" {
            let products = ["yandexbrowser": "ru.yandex.desktop.yandex-browser",
                            "telemost": "ru.yandex.desktop.telemost"]
            if parts.count > 1, let product = products[parts[1]] { return [product] }
            return Set(products.values)
        }
        let aliases: [String: String] = ["firefox": "org.mozilla.firefox",
            "microsoft edge": "com.microsoft.edgemac", "bravesoftware": "com.brave.browser",
            "arc": "company.thebrowser.browser", "vivaldi": "com.vivaldi.vivaldi"]
        return [aliases[entry] ?? entry]
    }

    /// Native uv cleanup owns its cache lock; this preflight also catches a
    /// running uv/uvx command, including caches configured outside the home.
    /// Unknown process state is busy, never permission for a destructive call.
    static func uvIsInUse() -> Bool {
        processActivity(["uv", "uvx"]) != .idle
    }

    enum DeveloperActivity: Equatable, Sendable {
        case idle
        /// `process` is nil when the only sign is a change within the last hour.
        case busy(process: String?)
        /// The check could not finish, so nothing proves the folder is idle.
        case unverified

        var obstacle: RemovalObstacle? {
            switch self {
            case .idle: return nil
            case .busy: return .inUse
            case .unverified: return .unverified
            }
        }

        var process: String? {
            if case .busy(let process) = self { return process }
            return nil
        }
    }

    static func developerIsInUse(_ url: URL) -> Bool { developerActivity(url) != .idle }

    static func developerActivity(_ url: URL) -> DeveloperActivity {
        let names = developerProcesses(for: url)
        guard !names.isEmpty else { return .idle }
        // The walk can take seconds, so the processes are read after it.
        let recent = Scanner.recentSkipReason(url, within: 3600)
        let processes = processActivity(names)
        guard processes == .idle else { return processes }
        switch recent {
        case nil: return .idle
        case .recent: return .busy(process: nil)
        default: return .unverified
        }
    }

    static func developerProcesses(for url: URL) -> Set<String> {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = url.standardizedFileURL.path
        if let modules = DevCleanManager.clangModuleCache,
           path == URL(fileURLWithPath: modules).standardizedFileURL.path {
            return ["Xcode", "xcodebuild", "swift", "swiftc", "swift-build", "swift-frontend", "clang", "clang++"]
        }
        let relative = path.hasPrefix(home.path + "/") ? String(path.dropFirst(home.path.count + 1)) : ""
        if relative.hasPrefix("Library/Developer/") { return ["Xcode", "xcodebuild", "Simulator", "swift", "swift-frontend", "clang"] }
        if relative == ".m2/repository" || relative.hasPrefix(".gradle/") { return ["java", "gradle", "mvn"] }
        if relative == ".npm" || relative == "Library/Caches/Yarn" { return ["node", "npm", "yarn"] }
        if relative == "Library/Caches/pip" { return ["pip", "pip3", "python", "python3"] }
        if relative == "Library/Caches/org.swift.swiftpm" { return ["swift", "swiftc", "swift-frontend", "Xcode"] }
        if relative == "Library/Caches/CocoaPods" { return ["pod", "ruby", "xcodebuild"] }
        if relative == "Library/Caches/org.carthage.CarthageKit" { return ["carthage", "xcodebuild"] }
        if relative == "Library/Caches/Homebrew" { return ["brew", "ruby"] }
        if relative == ".android/cache" { return ["java", "adb", "emulator"] }
        if relative == ".sdkman/archives" { return ["sdk", "java", "unzip", "curl"] }
        if relative == "Library/Caches/go-build" || relative == "go/pkg/mod" { return ["go", "gopls"] }
        if relative.hasPrefix(".cargo/") { return ["cargo", "rustc"] }
        if relative == ".pub-cache" { return ["dart", "flutter"] }
        if relative.hasPrefix("Library/Containers/com.docker.docker/") { return ["Docker", "com.docker.backend", "dockerd"] }
        if relative.hasPrefix(".orbstack/") { return ["OrbStack", "orb", "orbstack"] }
        switch url.lastPathComponent {
        case "node_modules": return ["node", "npm", "yarn", "pnpm"]
        case ".build": return ["swift", "swiftc", "swift-build", "swift-test", "swift-run", "swift-package",
                                 "swift-frontend", "clang", "Xcode"]
        case "target": return ["cargo", "rustc"]
        default: return []
        }
    }

    /// Which of `names` run now. A failed lookup is `unverified`, never `idle`.
    static func processActivity(_ names: Set<String>) -> DeveloperActivity {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        // Kernel short names can truncate long helper names such as Docker's.
        // Match executable basenames in full command lines, never a bare substring.
        task.arguments = ["-fl", processPattern(names)]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return .unverified }
        let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        watchdog.cancel()
        switch task.terminationStatus {
        case 0:
            let running = processNames(in: String(decoding: data, as: UTF8.self), matching: names)
            return .busy(process: running.isEmpty ? nil : running.joined(separator: ", "))
        case 1: return .idle
        default: return .unverified
        }
    }

    /// The members of `names` found in `pgrep -fl` lines ("pid command line").
    /// Only the names leave this function; arguments can hold private data.
    static func processNames(in listing: String, matching names: Set<String>) -> [String] {
        let commands = listing.split(separator: "\n").map { $0.drop { $0.isNumber }.drop { $0 == " " } }
        return names.sorted().filter { name in
            commands.contains { $0.range(of: processPattern([name]), options: .regularExpression) != nil }
        }
    }

    static func processPattern(_ names: Set<String>) -> String {
        let names = names.sorted().map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return "(^|/)(\(names))([[:space:]]|$)"
    }
}
