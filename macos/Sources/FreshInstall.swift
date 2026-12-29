import Foundation
import Security
import ServiceManagement
import UserNotifications

enum FreshInstall {
    static let environmentKey = "MACDIRSTAT_FRESH_INSTALL"
    private static let approvalKey = "approvedFreshInstall"

    // Match the confirmed reinstall to just its own relaunch. A command-line
    // option, expired request or ordinary restart alone cannot trigger a reset.
    static func authorize(_ token: String, defaults: UserDefaults = .standard) {
        defaults.set(token, forKey: approvalKey)
    }

    static func consumeApproval(_ token: String?, defaults: UserDefaults, domain: String) -> Bool {
        guard let approval = defaults.persistentDomain(forName: domain)?[approvalKey] as? String else { return false }
        defaults.removeObject(forKey: approvalKey)
        return token == approval && !approval.isEmpty
    }

    // Run after the old process has stopped writing preferences and history,
    // before SwiftUI, Sparkle, scheduled scans or onboarding read them.
    static func finishIfRequested() throws {
        guard let id = Bundle.main.bundleIdentifier,
              id == VersionInstaller.releaseID || VersionInstaller.isDevelopment,
              consumeApproval(ProcessInfo.processInfo.environment[environmentKey], defaults: .standard, domain: id) else { return }
        unsetenv(environmentKey)
        let login = SMAppService.mainApp
        if login.status == .enabled || login.status == .requiresApproval { try login.unregister() }
        for target in CloudTarget.load() {
            let status = CloudCredentials.forget(target)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        }
        let library = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        try clearData(in: library, defaults: .standard, domain: id)
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    static func clearData(in library: URL, defaults: UserDefaults, domain: String) throws {
        // Only app-owned paths, never scan locations or paths from preferences.
        let paths = ["Application Support/" + domain, "Caches/" + domain, "HTTPStorages/" + domain,
                     "HTTPStorages/" + domain + ".binarycookies", "Saved Application State/" + domain + ".savedState"]
        for path in paths {
            let url = library.appendingPathComponent(path)
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { continue }
        }
        defaults.removePersistentDomain(forName: domain)
    }
}
