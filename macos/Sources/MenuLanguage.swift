import AppKit

// The menu bar keeps the language that the app started with. This gives its items the chosen language, with Apple's own words for the standard ones.
@MainActor
final class MenuLanguage: NSObject {
    static let shared = MenuLanguage()
    private static let app = "MacDirStat"
    private let launch = Bundle.preferredLocalizations(from: Localization.languages, forPreferences: UserDefaults.standard.stringArray(forKey: "AppleLanguages")).first ?? "en"
    // For each language, the texts of macOS and then those of the app.
    private struct Table {
        var texts: [String: [String: String]] = [:]
        var keys: [String: [String: String]] = [:]

        mutating func add(_ code: String, _ table: [String: String]) {
            texts[code] = table
            keys[code] = Dictionary(table.sorted { $0.key < $1.key }.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        }
    }
    // The languages that titles can be in now: the first one, and those chosen since then.
    private lazy var used = [launch]
    private var loaded: Set<String> = []
    private var tables: [Table] = []
    private var changing = false
    private var waiting = false

    func start() {
        if Localization.shared.state.code != launch { apply() }
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(updated), name: name, object: nil)
        }
    }

    func apply() {
        guard !changing, let menu = NSApp.mainMenu else { return }
        changing = true
        defer { changing = false }
        translate(menu)
    }

    // SwiftUI puts its own titles back each time a menu opens, so those change right away.
    // It also builds new menus apart from the menu bar and then swaps them in, so everything is checked once more after that.
    @objc private func updated(_ notification: Notification) {
        guard !changing, !tables.isEmpty || Localization.shared.state.code != launch else { return }
        // AppKit can post more notifications while validating a submenu.
        changing = true
        defer { changing = false }
        if let menu = notification.object as? NSMenu, let index = notification.userInfo?["NSMenuItemIndex"] as? Int, menu.items.indices.contains(index) {
            var top = menu
            while let parent = top.supermenu { top = parent }
            if top === NSApp.mainMenu { translate(menu.items[index]) }
        }
        guard !waiting else { return }
        waiting = true
        DispatchQueue.main.async {
            self.waiting = false
            self.apply()
        }
    }

    // Apple uses other codes for some languages, and has no Estonian.
    private static let codes = ["nb": "no", "pt": "pt_BR", "zh-Hans": "zh_CN", "zh-HK": "zh_HK"]

    private func load(_ code: String) {
        guard loaded.insert(code).inserted else { return }
        let kit = "/System/Library/Frameworks/AppKit.framework/Resources/", swift = "/System/Library/Frameworks/SwiftUI.framework/Resources/"
        let files = [swift + "MainMenu", kit + "MenuCommands", kit + "InputManager", kit + "DictationManager", kit + "Services", kit + "WindowTabs"]
        if tables.isEmpty { tables = Array(repeating: Table(), count: files.count + 1) }
        for (index, file) in files.enumerated() {
            guard let table = NSDictionary(contentsOfFile: file + ".loctable") else { continue }
            let texts = table[Self.codes[code] ?? code] ?? table["en"]
            tables[index].add(code, (texts as? [String: Any])?.compactMapValues { $0 as? String } ?? [:])
        }
        if let url = Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: code),
           let own = NSDictionary(contentsOf: url) as? [String: String] { tables[files.count].add(code, own) }
    }

    private func translate(_ menu: NSMenu) { for item in menu.items { translate(item) } }

    private func translate(_ item: NSMenuItem) {
        // The Window menu also lists open windows, which have the names of folders.
        guard !item.isSeparatorItem, item.action != #selector(NSWindow.makeKeyAndOrderFront(_:)) else { return }
        if let title = text(item.title), title != item.title {
            item.title = title
            // Reading accessibilityTitle() can open the menu for inspection and
            // recursively revalidate it. Update VoiceOver with the translated title directly.
            _ = item.perform(NSSelectorFromString("accessibilitySetOverrideValue:forAttribute:"), with: title, with: NSAccessibility.Attribute.title)
        }
        if let menu = item.submenu {
            if menu.title != item.title { menu.title = item.title }
            translate(menu)
        }
    }

    private func text(_ title: String) -> String? {
        let target = Localization.shared.state.code
        let plain = title.replacingOccurrences(of: Self.app, with: "%@")
        if !used.contains(target) { used.append(target) }
        used.forEach(load)
        // New texts from macOS come in the launch language. Others were translated here before.
        for code in used where code != target {
            for table in tables {
                for value in Set([title, plain]) {
                    guard let key = table.keys[code]?[value], let result = table.texts[target]?[key] else { continue }
                    return result.replacingOccurrences(of: "%@", with: Self.app)
                }
            }
        }
        return nil
    }
}
