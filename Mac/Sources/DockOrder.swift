import AppKit
import ApplicationServices

/// Dock 中应用图标从前到后的排列，包括固定的应用和临时运行的应用。
struct DockOrder {
    private var names: [URL: String] = [:]

    /// 读不到时返回 nil，由调用方保留原有顺序。
    mutating func read() -> [String]? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let lists = Self.value(root, "AXChildren") as? [AXUIElement] ?? []
        let items = lists.flatMap { Self.value($0, "AXChildren") as? [AXUIElement] ?? [] }
        let order = items.compactMap { item -> String? in
            guard Self.value(item, "AXSubrole") as? String == "AXApplicationDockItem",
                  let url = Self.value(item, "AXURL") as? URL else { return nil }
            if let name = names[url] { return name }
            // 按标识而不是路径对应。Safari 等系统应用在 Dock 里的路径与运行路径不同。
            let name = Bundle(url: url)?.bundleIdentifier
            names[url] = name
            return name
        }
        return order.isEmpty ? nil : order
    }

    private static func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    /// 不在 Dock 中的应用排在最后，彼此保持原有先后。
    static func sort(_ entries: [RunningApps.Entry], by dock: [String]) -> [RunningApps.Entry] {
        let ranks = Dictionary(dock.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        return entries.enumerated()
            .sorted { (ranks[$0.element.bundle] ?? .max, $0.offset) < (ranks[$1.element.bundle] ?? .max, $1.offset) }
            .map(\.element)
    }
}
