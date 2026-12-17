import Foundation

nonisolated struct DesktopShortcut: Hashable, Identifiable {
    let code: Int
    let mods: Int
    var id: Int { mods * 256 + code }

    static let delete = Self(code: 42, mods: 0)
    static let commandReturn = Self(code: 40, mods: 8)
    static let paste = Self(code: 25, mods: 8)

    var repeatsWhileHeld: Bool { self == .delete }

    static let modifiers = [("⌃", 2), ("⌥", 4), ("⇧", 1), ("⌘", 8)]
    static let keys: [(String, Int)] = {
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890".enumerated().map { (String($0.element), $0.offset + 4) }
        return letters + [("↩\u{FE0E}", 40), ("Esc", 41), ("⌫", 42), ("Tab", 43), ("␣", 44),
                          ("-", 45), ("=", 46), ("[", 47), ("]", 48), (";", 51), ("\u{60}", 53),
                          (",", 54), (".", 55), ("/", 56), ("→", 79), ("←", 80), ("↓", 81), ("↑", 82)]
    }()

    var title: String {
        let prefix = Self.modifiers.filter { mods & $0.1 != 0 }.map(\.0).joined()
        return prefix + (Self.keys.first { $0.1 == code }?.0 ?? "")
    }

    var events: [DesktopInput] { DesktopInput.key(code, mods: mods) }

    func scopedEvent(bundle: String) -> DesktopInput {
        DesktopInput(t: "appShortcut", code: code, mods: mods, msg: bundle)
    }

    /// 应用专属按键放在通用栏之前。同一组合已配置为全局时，服从全局的顺序与显示偏好。
    static func scoped(saved: String, hidden: String, global: String) -> [Self] {
        let reserved = Set(decode(global) + builtIn)
        return visible(saved, hidden: hidden).filter { !reserved.contains($0) }
    }

    static func decode(_ raw: String) -> [Self] {
        var seen = Set<Int>()
        return raw.split(separator: ",").compactMap {
            guard let id = Int($0), (256..<4096).contains(id), seen.insert(id).inserted,
                  keys.contains(where: { $0.1 == id % 256 }) else { return nil }
            return Self(code: id % 256, mods: id / 256)
        }
    }

    static func visible(_ saved: String, hidden: String) -> [Self] {
        let disabled = Set(decode(hidden))
        return decode(saved).filter { !disabled.contains($0) }
    }

    /// 快捷键栏自带的按键，顺序固定。
    static let builtIn: [Self] = [
        (43, 0), (delete.code, delete.mods), (40, 0), (80, 0), (82, 0), (81, 0), (79, 0), (41, 0),
        (6, 2), (4, 8), (6, 8), (paste.code, paste.mods), (27, 8), (29, 8), (22, 8), (14, 8), (40, 1), (commandReturn.code, commandReturn.mods)
    ].map { Self(code: $0.0, mods: $0.1) }

    /// 快捷键栏实际显示的按键：先是自己加的，再是内置的；两组里被关掉的都不显示，重复的只留第一个。
    static func bar(saved: String, hidden: String) -> [Self] {
        let groups = groups(saved: saved, hidden: hidden)
        return groups.leading + groups.trailing
    }

    // 符号始终位于自定义键和 Tab 之后，即使隐藏了 Tab、删除或回车。
    static func groups(saved: String, hidden: String) -> (leading: [Self], trailing: [Self]) {
        let disabled = Set(decodeAny(hidden))
        var seen = Set<Int>()
        func include(_ key: Self) -> Bool { !disabled.contains(key) && seen.insert(key.id).inserted }
        return ((decode(saved) + builtIn.prefix(1)).filter(include), builtIn.dropFirst().filter(include))
    }

    /// 隐藏列表里既有自己加的组合键，也有不带修饰键的内置键。
    static func decodeAny(_ raw: String) -> [Self] {
        var seen = Set<Int>()
        return raw.split(separator: ",").compactMap {
            guard let id = Int($0), (0..<4096).contains(id), seen.insert(id).inserted,
                  keys.contains(where: { $0.1 == id % 256 }) else { return nil }
            return Self(code: id % 256, mods: id / 256)
        }
    }

    static func modifierName(_ bit: Int) -> LocalizedStringResource {
        switch bit {
        case 2: "Control"
        case 4: "Option"
        case 1: "Shift"
        default: "Command"
        }
    }

    static func encode(_ shortcuts: [Self]) -> String {
        shortcuts.map { String($0.id) }.joined(separator: ",")
    }
}

/// 应用偏好优先，其次为用户设置的全局值，未指定时使用对应应用的默认值。
nonisolated struct DesktopSymbols: RawRepresentable, Equatable {
    private var overrides: [String: [String: Bool]] = [:]

    init() {}

    init?(rawValue: String) {
        guard let values = try? JSONDecoder().decode([String: [String: Bool]].self, from: Data(rawValue.utf8)) else { return nil }
        overrides = values
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: (try? encoder.encode(overrides)) ?? Data(), as: UTF8.self)
    }

    func shown(_ symbol: DesktopSymbol, in bundle: String?) -> Bool {
        let app = bundle?.lowercased() ?? ""
        return overrides[app]?[symbol.rawValue] ?? overrides[""]?[symbol.rawValue]
            ?? (symbol == .slash || ([.dollar, .at].contains(symbol) && app == "com.openai.codex"))
    }

    mutating func set(_ symbol: DesktopSymbol, visible: Bool, in bundle: String?) {
        overrides[bundle?.lowercased() ?? "", default: [:]][symbol.rawValue] = visible
    }

    mutating func reset(in bundle: String?) {
        overrides[bundle?.lowercased() ?? ""] = nil
    }

    func hasOverrides(in bundle: String?) -> Bool {
        overrides[bundle?.lowercased() ?? ""] != nil
    }
}

nonisolated enum PromptText {
    static func append(_ strings: [String], to draft: String) -> String {
        let pasted = strings.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !pasted.isEmpty else { return draft }
        let newline = !draft.isEmpty && !draft.hasSuffix("\n") && !pasted.hasPrefix("\n")
        return draft + (newline ? "\n" : "") + pasted
    }
}
