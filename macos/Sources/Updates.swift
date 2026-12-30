import AppKit
import Sparkle
import SwiftUI

struct VersionNote: Identifiable {
    let version: String
    let markdown: String
    var id: String { version }

    static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
    }

    static func history() -> [VersionNote] {
        let pattern = /(?m)^##[ \t]+([0-9]+\.[0-9]+(?:\.[0-9]+)?)[ \t]*\r?$/
        guard let url = Bundle.main.url(forResource: "versions", withExtension: "md"),
              let body = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let headings = body.matches(of: pattern)
        return headings.enumerated().compactMap { index, heading in
            let version = String(heading.1)
            guard version.compare(current, options: .numeric) != .orderedDescending else { return nil }
            let end = index + 1 < headings.count ? headings[index + 1].range.lowerBound : body.endIndex
            let markdown = body[heading.range.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            return VersionNote(version: version, markdown: markdown)
        }
    }
}

@MainActor @Observable
final class Updates: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    static let shared = Updates()
    nonisolated static let project = URL(string: "https://github.com/paul-rodenburg/macdirstat")!
    nonisolated static let api = "https://api.github.com/repos/paul-rodenburg/macdirstat/releases"
    nonisolated static let releases = project.appendingPathComponent("releases")

    private(set) var status = String(localized: "Check GitHub Releases for a newer version.")
    private(set) var button = String(localized: "Check for Updates")
    private(set) var working = false
    private(set) var fraction: Double?
    private(set) var automatic = false
    // The versions after the installed one, newest first. Empty when there is no update.
    private(set) var notes = [VersionNote]()
    @ObservationIgnored private var releases = [MacRelease]()
    private(set) var supportsInstallation = false

    var recovery = false
    @ObservationIgnored private var updater: SPUUpdater?
    private var action: (() -> Void)? { didSet { found = action != nil } }
    private(set) var found = false
    private var cancelDownloadOrCheck: (() -> Void)?
    private var expected: UInt64 = 0
    private var received: UInt64 = 0
    private(set) var pendingInstall = false
    private var startupCheck = false
    @ObservationIgnored private var feed: String?

    var cancellable: Bool { cancelDownloadOrCheck != nil }
    func cancel() { cancelDownloadOrCheck?() }

    func start() {
        Localization.shared.changed = { old, new in
            MenuLanguage.shared.apply()
            self.status = Localization.translate(self.status, from: old, to: new)
            self.button = Localization.translate(self.button, from: old, to: new)
        }
        guard Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else {
            status = String(localized: "Development build. Check which macOS release is available on GitHub.")
            return
        }
        let engine = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        updater = engine
        do {
            try engine.start()
            supportsInstallation = true
            automatic = engine.automaticallyChecksForUpdates
            if automatic, !engine.sessionInProgress {
                startupCheck = true
                begin(String(localized: "Checking GitHub Releases…"))
                Task {
                    let available = await findFeed()
                    guard available, automatic, !engine.sessionInProgress else {
                        startupCheck = false
                        return ready(String(localized: "Check for Updates"), available ? String(localized: "Check GitHub Releases for a newer version.") : String(localized: "No stable macOS releases have been published on GitHub yet."))
                    }
                    engine.checkForUpdatesInBackground()
                }
            }
        } catch {
            status = error.localizedDescription
        }
    }

    func setAutomatic(_ enabled: Bool) {
        guard let updater else { return }
        updater.automaticallyChecksForUpdates = enabled
        updater.automaticallyDownloadsUpdates = enabled
        automatic = enabled
        if !enabled && startupCheck { cancelDownloadOrCheck?() }
        if !working && action == nil {
            status = enabled ? String(localized: "Automatic updates are enabled.") : String(localized: "Automatic updates are off.")
        }
    }

    func disableAfterRestore() {
        if updater != nil {
            setAutomatic(false)
        } else {
            // A manual restore from a local build switches to the release app's
            // preference domain. Prevent the older build from updating on launch.
            let defaults = UserDefaults(suiteName: VersionInstaller.releaseID)
            defaults?.set(false, forKey: "SUEnableAutomaticChecks")
            defaults?.set(false, forKey: "SUAutomaticallyUpdate")
        }
    }

    func advance() {
        guard !working else { return }
        guard let updater else {
            checkDevelopmentBuild()
            return
        }
        guard supportsInstallation else { return }
        if let action {
            if pendingInstall, Router.shared.hasScans {
                let alert = NSAlert()
                alert.messageText = String(localized: "Restart to Update?")
                alert.informativeText = String(localized: "Open scans close. Save a report first if you want to keep one.")
                alert.addButton(withTitle: String(localized: "Restart"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            action()
        } else if updater.canCheckForUpdates {
            begin(String(localized: "Checking GitHub Releases…"))
            Task {
                guard await findFeed() else { return ready(String(localized: "Check for Updates"), String(localized: "No stable macOS releases have been published on GitHub yet.")) }
                updater.checkForUpdates()
            }
        }
    }

    private func checkDevelopmentBuild() {
        begin(String(localized: "Checking GitHub Releases…"))
        Task {
            do {
                releases = try await MacRelease.list()
                if let build = releases.first?.build {
                    notes = MacRelease.notes(releases, after: MacRelease.current, upTo: build)
                    ready(String(localized: "Check for Updates"), String(localized: "Latest macOS release is \(build). Install the signed app to enable in-app updates."))
                } else {
                    ready(String(localized: "Check for Updates"), String(localized: "No stable macOS releases have been published on GitHub yet."))
                }
            } catch {
                ready(String(localized: "Check for Updates"), String(localized: "Could not check GitHub Releases. \(error.localizedDescription)"))
            }
        }
    }

    // Each macOS release carries its own feed. Releases with only Windows files have none, so look for the newest that does.
    // The feed in Info.plist remains the fallback when the list cannot be read.
    private func findFeed() async -> Bool {
        guard let releases = try? await MacRelease.list() else { return true }
        self.releases = releases
        feed = releases.first?.feed.absoluteString
        return feed != nil
    }

    func feedURLString(for updater: SPUUpdater) -> String? { feed }

    private func begin(_ message: String) {
        status = message
        working = true
        fraction = nil
        action = nil
    }

    private func ready(_ title: String, _ message: String, action: (() -> Void)? = nil) {
        status = message
        button = title
        working = false
        fraction = nil
        cancelDownloadOrCheck = nil
        self.action = action
    }

    // The signed feed describes only the newest version. The GitHub releases have the notes of those before it.
    private func saveNotes(_ item: SUAppcastItem) {
        let newest = VersionNote(version: item.displayVersionString, markdown: item.itemDescription ?? "")
        let others = MacRelease.notes(releases.filter { $0.build != item.versionString }, after: MacRelease.current, upTo: item.versionString)
        notes = [newest] + others
    }

    func show(_ request: SPUUpdatePermissionRequest,
                                     reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: automatic,
                                         automaticUpdateDownloading: NSNumber(value: automatic),
                                         sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        startupCheck = false
        begin(String(localized: "Checking GitHub Releases…"))
        cancelDownloadOrCheck = cancellation
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        saveNotes(item)
        if item.isInformationOnlyUpdate {
            ready(String(localized: "Check for Updates"), String(localized: "Version \(item.displayVersionString) is available on GitHub Releases."))
            reply(.dismiss)
            return
        }
        pendingInstall = state.stage == .installing
        if pendingInstall {
            ready(String(localized: "Restart and Update"), String(localized: "Version \(item.displayVersionString) is ready to install.")) { reply(.install) }
        } else if state.stage == .downloaded {
            ready(String(localized: "Prepare Update"), String(localized: "Version \(item.displayVersionString) has been downloaded.")) { reply(.install) }
        } else {
            ready(String(localized: "Download Update"), String(localized: "Version \(item.displayVersionString) is available.")) { reply(.install) }
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        notes = []
        ready(String(localized: "Check for Updates"), error.localizedDescription)
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        pendingInstall = false
        ready(String(localized: "Check for Updates"), error.localizedDescription)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        received = 0
        expected = 0
        begin(String(localized: "Downloading update…"))
        cancelDownloadOrCheck = cancellation
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expected = expectedContentLength
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += min(length, UInt64.max - received)
        if expected > 0 { fraction = min(1, Double(received) / Double(expected)) }
    }

    func showDownloadDidStartExtractingUpdate() {
        cancelDownloadOrCheck = nil
        begin(String(localized: "Verifying and preparing update…"))
    }

    func showExtractionReceivedProgress(_ progress: Double) { fraction = progress }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        pendingInstall = true
        ready(String(localized: "Restart and Update"), String(localized: "Version \(notes.first?.version ?? "") is ready to install.")) { reply(.install) }
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        begin(String(localized: "Installing update…"))
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        pendingInstall = false
        ready(String(localized: "Check for Updates"), String(localized: "The update was installed."))
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        if working { ready(String(localized: "Check for Updates"), status) }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) { saveNotes(item) }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        saveNotes(item)
        startupCheck = false
        pendingInstall = true
        ready(String(localized: "Restart and Update"), String(localized: "Version \(item.displayVersionString) will install when you quit.")) { [weak self] in
            self?.begin(String(localized: "Installing update…"))
            install()
        }
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        startupCheck = false
        if let error {
            pendingInstall = false
            ready(String(localized: "Check for Updates"), error.localizedDescription)
        } else if !pendingInstall && action == nil {
            ready(String(localized: "Check for Updates"), String(localized: "Check GitHub Releases for a newer version."))
        }
    }
}
