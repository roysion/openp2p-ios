import SwiftUI

/// Two-language UI. The product ships Chinese-first (matches console.openp2p.cn)
/// with English available in Settings.
enum L10n {
    enum Lang: String, CaseIterable, Identifiable {
        case zh, en
        var id: String { rawValue }
        var label: String { self == .zh ? "简体中文" : "English" }
    }

    private static let defaultsKey = "ui.lang"

    static var lang: Lang {
        get {
            if let raw = UserDefaults.standard.string(forKey: defaultsKey), let l = Lang(rawValue: raw) {
                return l
            }
            let preferred = Locale.preferredLanguages.first ?? "zh"
            return preferred.hasPrefix("zh") ? .zh : .en
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    static var isChinese: Bool { lang == .zh }

    /// Inline translation keeps strings next to the view that uses them, so a
    /// missing translation is visible in code review rather than at runtime.
    static func s(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }
}
