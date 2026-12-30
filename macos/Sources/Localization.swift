import Foundation
import Observation

// The interface language. Views that show a text read it through here, so they change as soon as another language is chosen.
final class Localization: Observable, @unchecked Sendable {
    static let shared = Localization()
    // The same languages as WinDirStat. English comes first, because it is used when nothing else fits.
    static let languages = ["en", "ar", "cs", "da", "de", "es", "et", "fi", "fr", "hi", "hu", "it", "ja", "ko", "nb", "nl", "pl", "pt", "ru", "sl", "sv", "tr", "uk", "zh-Hans", "zh-HK"]
    // Each language by its own name.
    static let names: [(code: String, name: String)] = languages.map { code in
        let locale = Locale(identifier: code), name = locale.localizedString(forIdentifier: code) ?? code
        return (code, name.prefix(1).uppercased(with: locale) + name.dropFirst())
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    private static let key = "AppleLanguages"

    struct State {
        var code: String
        var bundle: Bundle
        var locale: Locale
        var rightToLeft: Bool
        var sizes: ByteCountFormatStyle
        var dates: Date.FormatStyle

        init(_ code: String) {
            self.code = code
            bundle = Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
            // Keep the region and the calendar, number and date settings of this Mac.
            var parts = Locale.Components(locale: .current)
            var language = Locale.Language.Components(identifier: code)
            if code == "zh-HK" { language.script = "Hant" }
            language.region = Locale.current.region
            parts.languageComponents = language
            locale = Locale(components: parts)
            rightToLeft = Locale.Language(identifier: code).characterDirection == .rightToLeft
            sizes = ByteCountFormatStyle(style: .file, spellsOutZero: false, locale: locale)
            dates = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
        }
    }

    private let registrar = ObservationRegistrar()
    private let lock = NSLock()
    private var stored: State

    // Called with the old and new texts, for the few places that store a text.
    var changed: ((Bundle, Bundle) -> Void)?

    // Looks up a stored text in another language. Texts with a value in them stay as they are.
    static func translate(_ text: String, from old: Bundle, to new: Bundle) -> String {
        guard let url = old.url(forResource: "Localizable", withExtension: "strings"), let table = NSDictionary(contentsOf: url) as? [String: String],
              let key = table.first(where: { $0.value == text })?.key else { return text }
        return new.localizedString(forKey: key, value: text, table: nil)
    }

    private init() { stored = State(Self.resolve(Self.chosen)) }

    var state: State {
        registrar.access(self, keyPath: \.state)
        return lock.withLock { stored }
    }

    // Empty when the app follows the language of macOS.
    static var chosen: String {
        guard let id = Bundle.main.bundleIdentifier,
              let list = UserDefaults.standard.persistentDomain(forName: id)?[key] as? [String],
              let code = list.first else { return "" }
        return match(code) ?? ""
    }

    // System Settings adds a region or script, such as nl-NL or zh-Hant-HK.
    static func match(_ code: String) -> String? {
        if languages.contains(code) { return code }
        guard let found = Bundle.preferredLocalizations(from: languages, forPreferences: [code]).first else { return nil }
        let wanted = Locale.Language(identifier: code).languageCode?.identifier
        return found.hasPrefix(wanted == "no" ? "nb" : wanted ?? "-") ? found : nil
    }

    private static func resolve(_ code: String) -> String {
        if !code.isEmpty { return code }
        let system = CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String]
        return Bundle.preferredLocalizations(from: languages, forPreferences: system ?? Locale.preferredLanguages).first ?? "en"
    }

    // The preference also gives system panels the right language after the next launch.
    func choose(_ code: String) {
        if code.isEmpty { UserDefaults.standard.removeObject(forKey: Self.key) } else { UserDefaults.standard.set([code], forKey: Self.key) }
        let next = State(Self.resolve(code))
        let old = state.bundle
        registrar.withMutation(of: self, keyPath: \.state) { lock.withLock { stored = next } }
        changed?(old, next.bundle)
    }

    // macOS places the window buttons and toolbars by the language of the Mac, not by that of the app. This only lasts until the app quits.
    static func setDirection() {
        var values = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        for key in ["AppleTextDirection", "NSForceRightToLeftWritingDirection"] { values[key] = shared.state.rightToLeft }
        UserDefaults.standard.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
    }

    static var bundle: Bundle { shared.state.bundle }
    static var locale: Locale { shared.state.locale }
    static func text(_ key: String) -> String { bundle.localizedString(forKey: key, value: key, table: nil) }

    // The plural form that a language uses for a whole number, by the rules of Unicode.
    enum Plural: String { case one, two, few, many, other }
    static func plural(_ value: Int, _ code: String) -> Plural {
        let ten = value % 10, hundred = value % 100
        let few = (2...4).contains(ten) && !(12...14).contains(hundred)
        switch code {
        case "cs": return value == 1 ? .one : (2...4).contains(value) ? .few : .other
        case "pl": return value == 1 ? .one : few ? .few : .other
        case "ru", "uk": return ten == 1 && hundred != 11 ? .one : few ? .few : .other
        case "sl": return hundred == 1 ? .one : hundred == 2 ? .two : (3...4).contains(hundred) ? .few : .other
        case "ar": return value == 1 ? .one : value == 2 ? .two : (3...10).contains(hundred) ? .few : hundred > 10 ? .many : .other
        case "fr", "hi", "pt": return value < 2 ? .one : .other
        default: return value == 1 ? .one : .other
        }
    }

    // A number with the name of what it counts, such as “3 files”.
    static func count(_ value: Int, _ name: String) -> String {
        let code = shared.state.code, form = plural(value, code)
        let key = form == .one ? name : name + "s"
        let word = form == .one || form == .other ? text(key) : bundle.localizedString(forKey: "\(key)|\(form.rawValue)", value: text(key), table: nil)
        // Arabic has a word for “two files”, and these other languages write no space.
        if code == "ar", form == .two { return word }
        return value.formatted() + (["ja", "ko", "zh-Hans", "zh-HK"].contains(code) ? "" : " ") + word
    }
}

// These take the place of Foundation's versions in the whole app, which only follow the language that the app started with.
extension String {
    init(localized key: String.LocalizationValue) {
        let state = Localization.shared.state
        self.init(localized: key, table: nil, bundle: state.bundle, locale: state.locale, comment: nil)
    }
}

extension BinaryInteger {
    func formatted() -> String { formatted(IntegerFormatStyle<Self>(locale: Localization.locale)) }
}

extension FormatStyle where Self == FloatingPointFormatStyle<Double>.Percent {
    static var share: Self { .init(locale: Localization.locale).precision(.fractionLength(1)) }
}
