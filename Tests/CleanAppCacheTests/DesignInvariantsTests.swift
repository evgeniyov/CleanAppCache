import XCTest
@testable import CleanAppCacheLib

/// Architectural guard, same shape as `DeletionRoutingTests`.
///
/// Two promises the design system makes are verbal: the palette is closed
/// (every colour is a `DesignTokens` member in `Theme.swift`) and `Fmt` is the
/// only size formatter (`ByteCountFormatter` follows the system locale, not the
/// in-app language switch — it printed "57,91 GB" into a Russian interface).
/// CI greps for both; this is the same check for a local `swift test`.
final class DesignInvariantsTests: XCTestCase {

    private var sourcesDirectory: URL {
        // …/Tests/CleanAppCacheTests/DesignInvariantsTests.swift → repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
    }

    /// Non-comment lines in `Sources/**/*.swift` containing `needle`, as
    /// "File.swift:line — text", skipping files named in `except`.
    private func offenders(containing needle: String, except: Set<String> = []) throws -> [String] {
        let fm = FileManager.default
        let enumerator = try XCTUnwrap(fm.enumerator(at: sourcesDirectory, includingPropertiesForKeys: nil),
                                       "could not enumerate \(sourcesDirectory.path)")
        var found: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let name = url.lastPathComponent
            guard !except.contains(name) else { continue }
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                if trimmed.contains(needle) {
                    found.append("\(name):\(index + 1) — \(trimmed)")
                }
            }
        }
        return found
    }

    func testOnlyThemeSpellsAColour() throws {
        let hits = try offenders(containing: "Color(hex", except: ["Theme.swift"])
        XCTAssertTrue(hits.isEmpty, """
            Colours are declared once, in Design/Theme.swift, and read through `Palette`:
            \(hits.joined(separator: "\n"))
            """)
    }

    func testOnlyFmtFormatsSizes() throws {
        let hits = try offenders(containing: "ByteCountFormatter")
        XCTAssertTrue(hits.isEmpty, """
            Sizes and speeds go through `Fmt` (Design/Format.swift):
            \(hits.joined(separator: "\n"))
            """)
    }

    func testEveryStorageCategoryAndRemainderIsLocalizedInBothLanguages() throws {
        let resources = sourcesDirectory.appendingPathComponent("CleanAppCacheLib/Resources")
        let keys = StorageCategory.allCases.map(\.titleKey)
            + StorageBreakdown.RemainderReason.allCases.map { "bk." + $0.rawValue }
        for language in ["en", "ru"] {
            let file = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            let strings = try XCTUnwrap(NSDictionary(contentsOf: file) as? [String: String],
                                        "could not parse \(file.path)")
            for key in keys {
                XCTAssertNotNil(strings[key], "\(language): missing localization for \(key)")
            }
        }
        XCTAssertEqual(StorageCategory.lightPalette.count, StorageCategory.allCases.count)
    }

    func testEveryNavHubAndScreenIsWiredAndLocalized() throws {
        let resources = sourcesDirectory.appendingPathComponent("CleanAppCacheLib/Resources")
        let allHubScreens = NavHub.allCases.flatMap(\.screens)
        let nonSettings = Screen.allCases.filter { $0 != .settings }
        XCTAssertEqual(Set(allHubScreens), Set(nonSettings), "every non-settings screen must belong to a hub")
        XCTAssertEqual(allHubScreens.count, nonSettings.count, "no screen may appear in two hubs")
        for hub in NavHub.allCases {
            XCTAssertTrue(hub.screens.contains(hub.primaryScreen))
            for screen in hub.screens {
                XCTAssertEqual(screen.hub, hub)
            }
        }
        XCTAssertNil(Screen.settings.hub)

        let keys = NavHub.allCases.map(\.titleKey) + Screen.allCases.map(\.titleKey)
        for language in ["en", "ru"] {
            let file = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            let strings = try XCTUnwrap(NSDictionary(contentsOf: file) as? [String: String],
                                        "could not parse \(file.path)")
            for key in keys {
                XCTAssertNotNil(strings[key], "\(language): missing navigation localization for \(key)")
            }
        }
    }
}
