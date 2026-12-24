import Foundation
import CoreServices

/// Names of the apps Spotlight knows anywhere on this Mac, for apps kept in
/// Documents or on an external disk, which the application folders do not show.
enum SpotlightApps {
    static let timeLimit: TimeInterval = 5

    /// Empty when Spotlight is unavailable. A query that runs out of time
    /// gives the names found so far: each one can only hide a folder.
    static func names() async -> Set<String> {
        await withCheckedContinuation { continuation in
            // The query needs a run loop and blocks its thread until it ends.
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date().addingTimeInterval(timeLimit)
                continuation.resume(returning: names(of: bundles(until: deadline), until: deadline))
            }
        }
    }

    /// An app in the Trash no longer owns its data.
    /// Nor does a faceless helper in `~/Library`: an updater stays there after its
    /// app is removed and carries the app's name. Apps with a window count even
    /// there, because launchers such as Steam install into `~/Library`.
    static func names(of bundles: [URL], until deadline: Date = .distantFuture,
                      home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Set<String> {
        let library = home.appendingPathComponent("Library").path
        var names: Set<String> = []
        var kept: [(url: URL, info: NSDictionary?)] = []
        for bundle in bundles where !bundle.pathComponents.contains(".Trash")
            && !bundle.pathComponents.contains(".Trashes") {
            var info: NSDictionary?
            if PathGuard.isUnder(bundle.path, library), Date() < deadline {
                info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
                if isFaceless(info) { continue }
            }
            names.insert(bundle.deletingPathExtension().lastPathComponent.lowercased())
            kept.append((bundle, info))
        }
        // Reading every other Info.plist is the slow half, so the file names go first.
        for (bundle, known) in kept {
            guard Date() < deadline else { break }
            let info = known ?? NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
            names.formUnion(AppManager.bundleNames(at: bundle, info: info, includingExecutable: true))
        }
        return names
    }

    /// Info.plist files spell these flags as a boolean, a number or a string.
    private static func isFaceless(_ info: NSDictionary?) -> Bool {
        ["LSUIElement", "LSBackgroundOnly"].contains { key in
            (info?[key] as? NSNumber)?.boolValue ?? (info?[key] as? NSString)?.boolValue ?? false
        }
    }

    private static func bundles(until deadline: Date) -> [URL] {
        let predicate = "kMDItemContentType == \"com.apple.application-bundle\""
        guard let query = MDQueryCreate(nil, predicate as CFString, nil, nil),
              MDQueryExecute(query, 0) else { return [] }
        while !MDQueryIsGatheringComplete(query), Date() < deadline {
            // Without a source the run loop returns at once instead of waiting.
            if CFRunLoopRunInMode(.defaultMode, 0.1, true) == .finished { usleep(20_000) }
        }
        MDQueryStop(query)
        return (0..<MDQueryGetResultCount(query)).compactMap { index in
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            let item = Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
            return (MDItemCopyAttribute(item, kMDItemPath) as? String).map { URL(fileURLWithPath: $0) }
        }
    }
}
