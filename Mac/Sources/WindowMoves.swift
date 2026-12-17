import Foundation

/// A move is tied to the exact windows and source displays offered in one preview.
@MainActor final class WindowMoves {
    struct Candidate {
        let bundle: String
        let window: WindowFit.Window
        let source: DesktopDisplay
        let original: CGRect
    }

    private struct Move {
        let candidate: Candidate
        let applied: CGRect
    }

    private let geometry: (CGRect) -> WindowFitGeometry?
    private var moved: [AnyHashable: Move] = [:]
    private var preview: [Int: Candidate] = [:]

    init(geometry: @escaping (CGRect) -> WindowFitGeometry?) { self.geometry = geometry }

    var hasMoves: Bool { !moved.isEmpty }

    func contains(_ id: AnyHashable) -> Bool { moved[id] != nil }

    func clearPreview() { preview.removeAll() }

    func offer(_ window: WindowFit.Window, id: Int, bundle: String, catalog: DisplayCatalog) -> Bool {
        guard let frame = window.read(), let owner = catalog.owner(of: frame), owner != catalog.selected,
              let source = catalog.items.first(where: { $0.id == owner }), !frame.isEmpty else { return false }
        preview[id] = Candidate(bundle: bundle, window: window, source: source, original: frame)
        return true
    }

    /// Keep the position relative to the usable area, accounting for the Dock and negative origins.
    static func target(_ frame: CGRect, from source: CGRect, to destination: CGRect) -> CGRect? {
        guard !source.isEmpty, !destination.isEmpty, !frame.isEmpty else { return nil }
        let width = min(frame.width, destination.width)
        let height = min(frame.height, destination.height)
        func fraction(_ offset: CGFloat, _ space: CGFloat) -> CGFloat {
            space > 0 ? min(1, max(0, offset / space)) : 0.5
        }
        let x = fraction(frame.minX - source.minX, source.width - frame.width)
        let y = fraction(frame.minY - source.minY, source.height - frame.height)
        return CGRect(x: destination.minX + floor(x * (destination.width - width)),
                      y: destination.minY + floor(y * (destination.height - height)),
                      width: width, height: height)
    }

    func move(ids: [Int], bundle: String, catalog: DisplayCatalog) -> Bool {
        guard !ids.isEmpty, ids.count <= preview.count, Set(ids).count == ids.count,
              let current = catalog.current, let destination = geometry(current.bounds)?.available else { return false }
        let requested = ids.compactMap { preview[$0] }
        guard requested.count == ids.count, requested.allSatisfy({ $0.bundle == bundle }) else { return false }
        var complete = true
        for candidate in requested {
            let window = candidate.window
            guard catalog.items.contains(candidate.source), candidate.source.id != current.id,
                  let frame = window.read(), FittedWindow.matches(frame, candidate.original),
                  let source = geometry(candidate.source.bounds)?.available,
                  let target = Self.target(frame, from: source, to: destination) else {
                complete = false
                continue
            }
            window.apply(target)
            guard let applied = window.read(), catalog.owner(of: applied) == current.id else {
                if let actual = window.read(), !FittedWindow.matches(actual, frame) { window.apply(frame) }
                complete = false
                continue
            }
            moved[window.id] = Move(candidate: candidate, applied: applied)
        }
        return complete
    }

    /// Restore after WindowFit releases its own temporary resize on the destination.
    func restore() {
        clearPreview()
        for move in moved.values {
            let window = move.candidate.window
            guard let frame = window.read(), FittedWindow.matches(frame, move.applied),
                  geometry(move.candidate.source.bounds) != nil else { continue }
            window.apply(move.candidate.original)
        }
        moved.removeAll()
    }
}
