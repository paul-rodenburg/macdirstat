import CryptoKit
import Foundation

struct VersionInstaller {
    static let releaseID = "com.paul-rodenburg.macdirstat"
    static var isDevelopment: Bool { Bundle.main.bundleIdentifier == releaseID + ".dev" }

    // The local build has no Sparkle updater. Pin the public release key for
    // explicit restores only, without giving a downloaded feed a say in trust.
    private static let releaseKey = "1sipbcyeZQZEhyjnB4co5PahO56xnvCZjgqy3V3ddKg="
    private let identifier: String
    private let publicKey: String
    private static var invalid: AppError { AppError(String(localized: "Could not verify this version.")) }

    init(bundle: Bundle = .main) throws {
        guard let id = bundle.bundleIdentifier else { throw Self.invalid }
        identifier = id
        if id == Self.releaseID + ".dev" {
            publicKey = Self.releaseKey
        } else if id == Self.releaseID, let key = bundle.infoDictionary?["SUPublicEDKey"] as? String {
            publicKey = key
        } else {
            throw Self.invalid
        }
    }

    struct Staged {
        let directory: URL
        let app: URL
        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
        func replace(_ installed: URL) throws {
            _ = try FileManager.default.replaceItemAt(installed, withItemAt: app, options: .usingNewMetadataOnly)
        }
    }

    // Verification and disk image handling run outside the UI. Only commit the
    // staged bundle after the final cancellation and active-deletion checks.
    func prepare(over installed: URL, feed: URL?, image: URL?, build: String) async throws -> Staged {
        let manager = FileManager.default
        guard !installed.path.contains("/AppTranslocation/"), manager.isWritableFile(atPath: installed.deletingLastPathComponent().path) else {
            throw AppError(String(localized: "Move MacDirStat to the Applications folder first."))
        }
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: installed, create: true)
        let stage = Staged(directory: directory, app: directory.appendingPathComponent(installed.lastPathComponent))
        do {
            let expectedID: String
            if let feed, let image {
                let dmg = directory.appendingPathComponent("update.dmg")
                try await download(feed: feed, image: image, to: dmg)
                try Task.checkCancellation()
                let volume = directory.appendingPathComponent("volume")
                try tool("/usr/bin/hdiutil", "attach", dmg.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", volume.path)
                defer { try? tool("/usr/bin/hdiutil", "detach", volume.path, "-force") }
                try tool("/usr/bin/ditto", volume.appendingPathComponent("MacDirStat.app").path, stage.app.path)
                expectedID = Self.releaseID
            } else {
                // Unpublished or offline builds can reinstall their verified local bundle.
                guard feed == nil, image == nil else { throw Self.invalid }
                try tool("/usr/bin/ditto", installed.path, stage.app.path)
                expectedID = identifier
            }
            try tool("/usr/bin/codesign", "--verify", "--deep", "--strict", stage.app.path)
            let info = NSDictionary(contentsOf: stage.app.appendingPathComponent("Contents/Info.plist"))
            guard info?["CFBundleIdentifier"] as? String == expectedID, info?["CFBundleVersion"] as? String == build else {
                throw Self.invalid
            }
            return stage
        } catch {
            stage.cleanUp()
            throw error
        }
    }

    private func download(feed: URL, image: URL, to destination: URL) async throws {
        func fetched(_ response: URLResponse) throws {
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw AppError(String(localized: "Couldn’t get this version from GitHub. Check your internet connection and try again."))
            }
        }
        let (xml, feedResponse) = try await URLSession.shared.data(from: feed)
        try fetched(feedResponse)
        let (file, response) = try await URLSession.shared.download(from: image)
        defer { try? FileManager.default.removeItem(at: file) }
        try fetched(response)
        try FileManager.default.moveItem(at: file, to: destination)
        guard let key = Data(base64Encoded: publicKey),
              let match = String(decoding: xml, as: UTF8.self).firstMatch(of: /sparkle:edSignature="([A-Za-z0-9+\/=]+)"/),
              let signature = Data(base64Encoded: String(match.1)),
              try Curve25519.Signing.PublicKey(rawRepresentation: key).isValidSignature(signature, for: Data(contentsOf: destination, options: .mappedIfSafe))
        else { throw Self.invalid }
    }

    private func tool(_ path: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Self.invalid }
    }
}
