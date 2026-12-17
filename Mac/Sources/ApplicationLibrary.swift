import AppKit

struct ApplicationLibrary: Sendable {
    struct Entry: Sendable {
        let app: InstalledApp
        let url: URL
    }

    let scan: @Sendable () async -> [Entry]
    let icon: @MainActor @Sendable (URL) -> NSImage
    let open: @MainActor @Sendable (Entry) async throws -> NSRunningApplication

    static func local() -> Self {
        Self(scan: {
            let task = Task.detached(priority: .utility) {
                let files = FileManager.default
                let roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                             files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
                return discover(roots, files: files)
            }
            return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }, icon: { NSWorkspace.shared.icon(forFile: $0.path) }, open: { entry in
            guard Self.read(entry.url, files: .default)?.app.bundle == entry.app.bundle else { throw CocoaError(.fileReadUnknown) }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            return try await NSWorkspace.shared.openApplication(at: entry.url, configuration: configuration)
        })
    }

    static func discover(_ roots: [URL], files: FileManager) -> [Entry] {
        var entries = [Entry]()
        for root in roots {
            guard let contents = files.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in contents {
                if Task.isCancelled { return [] }
                guard url.pathExtension.lowercased() == "app" else { continue }
                contents.skipDescendants()
                if let entry = read(url, files: files) { entries.append(entry) }
            }
        }
        return entries
    }

    private static func read(_ url: URL, files: FileManager) -> Entry? {
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = identifier(info, excluding: Bundle.main.bundleIdentifier) else { return nil }
        let alias = url.deletingPathExtension().lastPathComponent
        let display = files.displayName(atPath: url.path)
        let name = display.lowercased().hasSuffix(".app") ? String(display.dropLast(4)) : display
        return Entry(app: InstalledApp(bundle: id, name: name.isEmpty ? alias : name, alias: alias), url: url)
    }

    static func identifier(_ info: [String: Any], excluding host: String?) -> String? {
        guard info["CFBundlePackageType"] as? String == "APPL",
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty, id != host,
              !["LSBackgroundOnly", "LSUIElement"].contains(where: { key in
                  (info[key] as? NSNumber)?.boolValue == true || (info[key] as? NSString)?.boolValue == true
              }) else { return nil }
        return id
    }
}

/// 通讯只接受本次列出的标识。即使同一应用安装了多个版本，也只打开列出时选定的副本。
struct ApplicationIndex {
    private var request: Int?
    private var entries = [String: ApplicationLibrary.Entry]()

    mutating func replace(_ items: [ApplicationLibrary.Entry], request: Int) -> [InstalledApp] {
        self.request = request
        entries = Dictionary(items.map { ($0.app.bundle, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.values.map(\.app).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.bundle < $1.bundle : order == .orderedAscending
        }
    }

    func resolve(_ bundle: String, request: Int) -> ApplicationLibrary.Entry? {
        self.request == request ? entries[bundle] : nil
    }
}
