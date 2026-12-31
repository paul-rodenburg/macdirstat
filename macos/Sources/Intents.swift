import AppIntents
import AppKit

// Actions for Shortcuts, Spotlight and Siri.
struct DiskEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Disk")
    static let defaultQuery = DiskQuery()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", image: .init(systemName: id == "/" ? "internaldrive" : "externaldrive")) }
}

struct DiskQuery: EnumerableEntityQuery {
    func allEntities() async throws -> [DiskEntity] { Disk.all().map { DiskEntity(id: $0.path, name: $0.name) } }
    func entities(for ids: [String]) async throws -> [DiskEntity] { try await allEntities().filter { ids.contains($0.id) } }
    func suggestedEntities() async throws -> [DiskEntity] { try await allEntities() }
    func defaultResult() async -> DiskEntity? { try? await allEntities().first }
}

struct ScanDiskIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan Disk"
    static let description = IntentDescription("Opens MacDirStat and shows what uses the space on a disk.")
    static let openAppWhenRun = true
    @Parameter(title: "Disk") var disk: DiskEntity
    static var parameterSummary: some ParameterSummary { Summary("Scan \(\.$disk)") }

    @MainActor func perform() async throws -> some IntentResult {
        Router.shared.open([URL(fileURLWithPath: disk.id)])
        return .result()
    }
}

struct ScanFolderIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan Folder"
    static let description = IntentDescription("Opens MacDirStat and shows what uses the space in a folder.")
    static let openAppWhenRun = true
    @Parameter(title: "Folder", supportedTypeIdentifiers: ["public.folder"]) var folder: IntentFile
    static var parameterSummary: some ParameterSummary { Summary("Scan \(\.$folder)") }

    @MainActor func perform() async throws -> some IntentResult {
        Router.shared.open([try folder.location()])
        return .result()
    }
}

struct FreeSpaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Free Space"
    static let description = IntentDescription("Returns the free space of a disk in gigabytes.")
    @Parameter(title: "Disk") var disk: DiskEntity
    static var parameterSummary: some ParameterSummary { Summary("Get the free space of \(\.$disk)") }

    func perform() async throws -> some IntentResult & ReturnsValue<Double> & ProvidesDialog {
        guard let found = Disk.all().first(where: { $0.path == disk.id }) else { throw AppError(String(localized: "This disk isn’t connected.")) }
        return .result(value: gigabytes(found.free), dialog: "\(Format.size(found.free)) free")
    }
}

struct FolderSizeIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Folder Size"
    static let description = IntentDescription("Returns the size on disk of a folder in gigabytes.")
    @Parameter(title: "Folder", supportedTypeIdentifiers: ["public.folder"]) var folder: IntentFile
    static var parameterSummary: some ParameterSummary { Summary("Get the size of \(\.$folder)") }

    func perform() async throws -> some IntentResult & ReturnsValue<Double> & ProvidesDialog {
        let path = try folder.location().path
        let size = await Task.detached { Scanner([path], options: .current()).run().used(false) }.value
        return .result(value: gigabytes(size), dialog: "\(Format.size(size))")
    }
}

struct LargestFilesIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Largest Files"
    static let description = IntentDescription("Returns the largest files in a folder.")
    @Parameter(title: "Folder", supportedTypeIdentifiers: ["public.folder"]) var folder: IntentFile
    @Parameter(title: "Number of Files", default: 10, inclusiveRange: (1, 100)) var count: Int
    static var parameterSummary: some ParameterSummary { Summary("Find the \(\.$count) largest files in \(\.$folder)") }

    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        let path = try folder.location().path, count = count
        let paths = await Task.detached { Scanner([path], options: .current()).run().largest(count).filter { !$0.flags.contains(.cloudOnly) }.map(\.path) }.value
        return .result(value: paths.map { IntentFile(fileURL: URL(fileURLWithPath: $0)) })
    }
}

private func gigabytes(_ bytes: Int64) -> Double { (Double(bytes) / 10_000_000).rounded() / 100 }

private extension IntentFile {
    func location() throws -> URL {
        guard let url = fileURL, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { throw AppError(String(localized: "Choose a folder on this Mac.")) }
        return url
    }
}

struct AppActions: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ScanDiskIntent(), phrases: ["Scan a disk with \(.applicationName)", "Scan \(\.$disk) with \(.applicationName)"], shortTitle: "Scan Disk", systemImageName: "internaldrive")
        AppShortcut(intent: ScanFolderIntent(), phrases: ["Scan a folder with \(.applicationName)"], shortTitle: "Scan Folder", systemImageName: "folder")
        AppShortcut(intent: FreeSpaceIntent(), phrases: ["Get the free space with \(.applicationName)", "Get the free space of \(\.$disk) with \(.applicationName)"], shortTitle: "Get Free Space", systemImageName: "chart.pie")
    }
}
