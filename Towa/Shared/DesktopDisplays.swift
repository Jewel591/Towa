import Foundation

nonisolated struct DesktopDisplay: Codable, Equatable, Sendable, Identifiable {
    let id: UInt32
    let name: String
    let bounds: CGRect
    let scale: Double
    let main: Bool
}

nonisolated struct DisplayCatalog: Codable, Equatable, Sendable {
    let items: [DesktopDisplay]
    let selected: UInt32
    let generation: Int

    var current: DesktopDisplay? { items.first { $0.id == selected } }

    static func decode(_ text: String?) -> Self? {
        guard let text, let result = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              result.generation > 0, result.current != nil,
              Set(result.items.map(\.id)).count == result.items.count else { return nil }
        return result
    }
}

nonisolated struct DisplayRoute {
    private(set) var catalog: DisplayCatalog?
    private(set) var ready = false
    private(set) var switching = false
    private var followMain = true

    mutating func beginChange() {
        switching = true
    }

    /// A new stream always gets a fresh generation, even if the pixel dimensions match.
    mutating func choose(_ displays: [DesktopDisplay], requested: UInt32? = nil, force: Bool = false) throws -> Bool {
        guard let primary = displays.first(where: { $0.main }) else { throw LinkError.missingVideo }
        let preferred = requested ?? (followMain ? primary.id : catalog?.selected)
        let chosen = displays.first { $0.id == preferred } ?? primary
        followMain = chosen.main
        let rebuild = force || catalog?.current != chosen
        let generation = (catalog?.generation ?? 0) + (rebuild ? 1 : 0)
        catalog = DisplayCatalog(items: displays, selected: chosen.id, generation: generation)
        switching = false
        if rebuild { ready = false }
        return rebuild
    }

    mutating func awaitPicture() { ready = false }

    mutating func confirm(_ generation: Int?) {
        guard let generation, generation == catalog?.generation else { return }
        ready = true
    }

    func accepts(_ generation: Int?) -> Bool {
        ready && !switching && catalog?.generation == generation
    }
}
