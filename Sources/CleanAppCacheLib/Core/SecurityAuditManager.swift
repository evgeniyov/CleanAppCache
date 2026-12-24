import Foundation

// MARK: - Security check model

/// One security-hygiene check. Everything here is READ-ONLY — the audit never
/// changes settings; it reports state and (when not passing) links the user to
/// the relevant System Settings pane so they can fix it themselves.
public struct SecurityCheck: Identifiable, Sendable {
    public enum Status: String, Sendable {
        case pass       // secure
        case fail       // insecure — should fix
        case warn       // not ideal / worth a look
        case unknown    // couldn't determine (e.g. sensor/setting unavailable)
    }

    public let id: String
    /// SF Symbol for the check.
    public let icon: String
    /// Localization keys (resolved in the view via Localizer).
    public let titleKey: String
    public let detailKey: String        // describes the current state
    public let fixHintKey: String?      // how to fix it (nil when passing)
    public let status: Status
    /// Optional System Settings deep link (`x-apple.systempreferences:…`).
    public let settingsURL: String?
    /// A delay in seconds that fills the `%@` in the string at `detailKey`.
    public var detailDelay: Int? = nil
}

// MARK: - Security audit manager

/// Pareto-style local security audit. Runs a set of read-only checks against
/// macOS security settings using public tools (`fdesetup`, `spctl`, `csrutil`,
/// `socketfilterfw`, `defaults`). No admin rights required; nothing is modified.
public actor SecurityAuditManager {
    public static let shared = SecurityAuditManager()
    private init() {}

    public func runAudit() async -> [SecurityCheck] {
        // Sequential: each check is a quick CLI call (tens of ms).
        let loginPreferences = Self.run("/usr/bin/defaults",
                                       ["export", "/Library/Preferences/com.apple.loginwindow", "-"])
            .map { Data($0.utf8) }
        let login = Self.loginChecks(propertyList: loginPreferences)
        return [
            fileVaultCheck(),
            firewallCheck(),
            gatekeeperCheck(),
            sipCheck(),
            login.automaticLogin,
            login.guest,
            softwareUpdateCheck(),
            screenLockCheck()
        ]
    }

    // MARK: - Individual checks

    /// Picks the detail string for a three-way check.
    ///
    /// `.unknown` gets its own message. Folding it into the "off" branch
    /// turns "the probe didn't run" into a
    /// confident, wrong claim that the user's disk is unencrypted or that SIP is
    /// disabled — the most alarming thing this screen can say, asserted from no
    /// evidence.
    private func detail(_ status: SecurityCheck.Status, _ base: String) -> String {
        switch status {
        case .pass:            return base + ".on"
        case .fail, .warn:     return base + ".off"
        case .unknown:         return base + ".unknown"
        }
    }

    private func fileVaultCheck() -> SecurityCheck {
        let out = Self.run("/usr/bin/fdesetup", ["status"])?.lowercased() ?? ""
        let status: SecurityCheck.Status =
            out.contains("filevault is on") ? .pass :
            out.contains("filevault is off") ? .fail : .unknown
        return SecurityCheck(
            id: "filevault", icon: "lock.shield",
            titleKey: "sec.filevault.title",
            detailKey: detail(status, "sec.filevault"),
            fixHintKey: status == .fail ? "sec.filevault.fix" : nil,
            status: status,
            settingsURL: "x-apple.systempreferences:com.apple.preference.security?FileVault"
        )
    }

    private func firewallCheck() -> SecurityCheck {
        let out = Self.run("/usr/libexec/ApplicationFirewall/socketfilterfw",
                           ["--getglobalstate"])?.lowercased() ?? ""
        let status: SecurityCheck.Status =
            out.contains("enabled") ? .pass :
            out.contains("disabled") ? .fail : .unknown
        return SecurityCheck(
            id: "firewall", icon: "firewall",
            titleKey: "sec.firewall.title",
            detailKey: detail(status, "sec.firewall"),
            fixHintKey: status == .fail ? "sec.firewall.fix" : nil,
            status: status,
            settingsURL: "x-apple.systempreferences:com.apple.preference.security?Firewall"
        )
    }

    private func gatekeeperCheck() -> SecurityCheck {
        let out = Self.run("/usr/sbin/spctl", ["--status"])?.lowercased() ?? ""
        let status: SecurityCheck.Status =
            out.contains("assessments enabled") ? .pass :
            out.contains("assessments disabled") ? .fail : .unknown
        return SecurityCheck(
            id: "gatekeeper", icon: "checkmark.shield",
            titleKey: "sec.gatekeeper.title",
            detailKey: detail(status, "sec.gatekeeper"),
            fixHintKey: status == .fail ? "sec.gatekeeper.fix" : nil,
            status: status,
            settingsURL: "x-apple.systempreferences:com.apple.preference.security?General"
        )
    }

    private func sipCheck() -> SecurityCheck {
        let out = Self.run("/usr/bin/csrutil", ["status"])?.lowercased() ?? ""
        // "Custom Configuration" means some protections were turned off
        // individually — reported before the plain enabled/disabled test,
        // because that output still contains the word "enabled" and would
        // otherwise be waved through as fully protected.
        let status: SecurityCheck.Status =
            out.contains("custom configuration") ? .warn :
            out.contains("status: enabled") ? .pass :
            out.contains("status: disabled") ? .fail : .unknown
        return SecurityCheck(
            id: "sip", icon: "shield.lefthalf.filled",
            titleKey: "sec.sip.title",
            detailKey: detail(status, "sec.sip"),
            fixHintKey: (status == .fail || status == .warn) ? "sec.sip.fix" : nil,
            status: status,
            settingsURL: nil    // only changeable from Recovery
        )
    }

    /// Only a readable preferences domain establishes that a key is absent.
    /// A failed command or malformed plist provides no evidence of protection.
    nonisolated static func loginChecks(propertyList: Data?) -> (automaticLogin: SecurityCheck, guest: SecurityCheck) {
        let preferences = propertyList.flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
        }
        let automaticStatus: SecurityCheck.Status
        if let preferences {
            if let value = preferences["autoLoginUser"] {
                if let user = value as? String {
                    automaticStatus = user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .pass : .fail
                } else { automaticStatus = .unknown }
            } else { automaticStatus = .pass }
        } else { automaticStatus = .unknown }
        let automaticLogin = SecurityCheck(
            id: "autologin", icon: "person.badge.key",
            titleKey: "sec.autologin.title",
            detailKey: automaticStatus == .fail ? "sec.autologin.on" :
                       automaticStatus == .pass ? "sec.autologin.off" : "sec.autologin.unknown",
            fixHintKey: automaticStatus == .fail ? "sec.autologin.fix" : nil,
            status: automaticStatus,
            // The System Settings extension ID, not the System Preferences-era
            // pane ID ("com.apple.preferences.users"): on 13+ the pane ID
            // doesn't resolve and Settings just opens wherever it last was.
            settingsURL: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension"
        )

        let guestStatus: SecurityCheck.Status
        if let preferences {
            if let value = preferences["GuestEnabled"] {
                if let enabled = value as? NSNumber, enabled == 1 { guestStatus = .warn }
                else if let enabled = value as? NSNumber, enabled == 0 { guestStatus = .pass }
                else { guestStatus = .unknown }
            } else { guestStatus = .pass }
        } else { guestStatus = .unknown }
        let guest = SecurityCheck(
            id: "guest", icon: "person.crop.circle.badge.questionmark",
            titleKey: "sec.guest.title",
            detailKey: guestStatus == .warn ? "sec.guest.on" :
                       guestStatus == .pass ? "sec.guest.off" : "sec.guest.unknown",
            fixHintKey: guestStatus == .warn ? "sec.guest.fix" : nil,
            status: guestStatus,
            settingsURL: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension"
        )
        return (automaticLogin, guest)
    }

    private func softwareUpdateCheck() -> SecurityCheck {
        Self.updatesCheck(
            schedule: Self.run("/usr/sbin/softwareupdate", ["--schedule"]),
            propertyList: Self.run("/usr/bin/defaults",
                                   ["export", "/Library/Preferences/com.apple.SoftwareUpdate", "-"])
                .map { Data($0.utf8) })
    }

    nonisolated static func updatesCheck(schedule: String?, propertyList: Data?) -> SecurityCheck {
        let preferences = propertyList.flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
        } ?? [:]
        // macOS writes these keys only once they are changed or managed, so a
        // missing key says nothing and must not read as "off".
        func setting(_ key: String) -> Bool? {
            guard let number = preferences[key] as? NSNumber else { return nil }
            return number == 1 ? true : number == 0 ? false : nil
        }

        // `softwareupdate --schedule` first. The `AutomaticCheckEnabled` key
        // is simply not written on current macOS — verified absent on macOS 27 —
        // so relying on it alone reports "couldn't read the update setting" on
        // every modern Mac while automatic checking is in fact switched on.
        let answer = schedule?.lowercased() ?? ""
        let checks = answer.contains("turned on") ? true
            : answer.contains("turned off") ? false : setting("AutomaticCheckEnabled")
        let securityInstallOff = setting("CriticalUpdateInstall") == false || setting("ConfigDataInstall") == false

        let status: SecurityCheck.Status
        let detailKey: String
        if checks == false {
            (status, detailKey) = (.warn, "sec.updates.off")
        } else if securityInstallOff {
            (status, detailKey) = (.warn, "sec.updates.securityOff")
        } else if checks == nil {
            (status, detailKey) = (.unknown, "sec.updates.unknown")
        } else if setting("AutomaticallyInstallMacOSUpdates") == false {
            // Installing macOS updates by hand is a reasonable choice, so it is
            // stated without a penalty.
            (status, detailKey) = (.pass, "sec.updates.manual.on")
        } else {
            (status, detailKey) = (.pass, "sec.updates.on")
        }
        return SecurityCheck(
            id: "updates", icon: "arrow.triangle.2.circlepath",
            titleKey: "sec.updates.title",
            detailKey: detailKey,
            fixHintKey: status == .warn ? "sec.updates.fix" : nil,
            status: status,
            // The extension ID opens this pane on macOS 13 and later.
            settingsURL: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"
        )
    }

    private func screenLockCheck() -> SecurityCheck {
        // The old `com.apple.screensaver askForPassword` read is kept only as a
        // fallback for older systems: the key is absent on macOS 27 (verified),
        // so on its own this check answered "unknown" on every modern Mac.
        Self.screenLockCheck(
            lockStatus: Self.run("/usr/sbin/sysadminctl", ["-screenLock", "status"], mergeStderr: true),
            askForPassword: Self.run("/usr/bin/defaults", ["read", "com.apple.screensaver", "askForPassword"]))
    }

    /// The longest delay that still passes. Up to here it is a grace period for
    /// someone who has just let the screen go dark; beyond it the Mac is open
    /// to whoever walks by.
    nonisolated static let longestLockDelay = 300

    /// `sysadminctl -screenLock status` is the supported query on current
    /// macOS, and it reports on stderr. It prints "screenLock delay is
    /// immediate" or "screenLock delay is <n> seconds" when a password is
    /// required and "screenLock is off" when it is not.
    nonisolated static func screenLockCheck(lockStatus: String?, askForPassword: String?) -> SecurityCheck {
        let answer = lockStatus?.lowercased() ?? ""
        var status: SecurityCheck.Status = .unknown
        var delay: Int?
        if answer.contains("screenlock is off") {
            status = .warn
        } else if let range = answer.range(of: "screenlock delay is ") {
            let value = answer[range.upperBound...]
            if value.hasPrefix("immediate") {
                status = .pass
            } else if let seconds = Int(value.prefix { $0.isNumber }) {
                status = seconds <= longestLockDelay ? .pass : .warn
                if seconds > 0 { delay = seconds }
            }
        } else if askForPassword == "1" {
            status = .pass
        } else if askForPassword == "0" {
            status = .warn
        }
        return SecurityCheck(
            id: "screenlock", icon: "lock.display",
            titleKey: "sec.screenlock.title",
            detailKey: delay != nil ? "sec.screenlock.delay.on" :
                       status == .pass ? "sec.screenlock.on" :
                       status == .warn ? "sec.screenlock.off" : "sec.screenlock.unknown",
            fixHintKey: status == .warn ? "sec.screenlock.fix" : nil,
            status: status,
            settingsURL: "x-apple.systempreferences:com.apple.preference.security?General",
            detailDelay: delay
        )
    }

    // MARK: - Subprocess helper

    /// Runs a tool and returns trimmed stdout, or nil on failure/non-zero exit.
    /// A watchdog terminates the process after `timeout` so a stuck tool can't
    /// hang the audit.
    /// `mergeStderr` folds stderr into the captured output — needed for tools
    /// like `sysadminctl`, which report their answer on stderr.
    private nonisolated static func run(_ launchPath: String,
                                        _ args: [String],
                                        timeout: TimeInterval = 6,
                                        mergeStderr: Bool = false) -> String? {
        guard FileManager.default.isExecutableFile(atPath: launchPath) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = mergeStderr ? pipe : FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return nil
        }
        let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        watchdog.cancel()
        guard task.terminationStatus == 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
