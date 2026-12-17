import Foundation
import SwiftUI

nonisolated enum NavigationVisibility: Equatable {
    case notReady, viewOnly, regularHeight, immersive, switchingDisplay, keyboard, preview, shelf, switchingApp
    case waiting, empty(NavigationEmptyReason?), visible

    var diagnostic: String {
        if case .empty(let reason) = self { return reason?.rawValue ?? "empty" }
        return String(describing: self)
    }
}

nonisolated struct NavigationHistory {
    private var previous: (NavigationVisibility, ContinuousClock.Instant)?

    mutating func transition(to state: NavigationVisibility, at now: ContinuousClock.Instant) -> String? {
        guard previous?.0 != state else { return nil }
        defer { previous = (state, now) }
        let line = "navigation visibility=\(state.diagnostic)"
        guard let previous else { return line }
        return line + " previous=\(previous.0.diagnostic) elapsedMs=\(Int((now - previous.1) / .milliseconds(1)))"
    }
}

@MainActor @Observable final class DesktopNavigation {
    struct Request {
        let number: Int
        let item: String
    }

    var receivesResults = false
    private var sequence = 0
    private(set) var pending: Request?
    private(set) var performed = 0
    var failed = false
    private(set) var snapshot: NavigationSnapshot?
    private(set) var icons = [String: UIImage]()

    private static func icon(_ item: NavigationItem) -> UIImage? {
        guard let side = item.glyphSide, let alpha = item.glyph else { return nil }
        let pixels = Data(alpha.flatMap { [$0, $0, $0, $0] })
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image).withRenderingMode(.alwaysTemplate)
    }

    func update(_ message: String?) {
        if message == nil { pending = nil; failed = false }
        snapshot = message.flatMap { try? JSONDecoder().decode(NavigationSnapshot.self, from: Data($0.utf8)) }
        icons = (snapshot?.items ?? []).reduce(into: [:]) { $0[$1.id] = Self.icon($1) }
    }

    func command(_ id: String, token: UUID) -> DesktopInput? {
        guard pending == nil, let snapshot, snapshot.token == token, snapshot.items.contains(where: { $0.id == id }),
              let bytes = try? JSONEncoder().encode(NavigationPress(token: token, id: id)) else { return nil }
        if receivesResults {
            sequence += 1
            pending = Request(number: sequence, item: id)
        }
        return DesktopInput(t: "navigation", kind: "press", msg: String(decoding: bytes, as: UTF8.self), t0: pending?.number)
    }

    @discardableResult func complete(_ number: Int, result: NavigationResult?) -> Bool {
        guard pending?.number == number else { return false }
        pending = nil
        if result == .performed { performed += 1 }
        else { failed = true }
        return true
    }
}

struct NavigationStatus: View {
    @Bindable var model: DesktopNavigation
    let timeout: () -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .task(id: model.pending?.number) {
                guard let request = model.pending else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                if model.complete(request.number, result: nil) { timeout() }
            }
            .sensoryFeedback(.selection, trigger: model.performed)
            .alert("Can’t Open Navigation Item", isPresented: $model.failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the active window on your Mac and try again.")
            }
    }
}

struct DesktopNavigationBar: View {
    let model: DesktopNavigation
    let send: ([DesktopInput]) -> Void
    let snapshot: NavigationSnapshot
    let vertical: Bool

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(snapshot.items) { item in
                Button {
                    if let event = model.command(item.id, token: snapshot.token) { send([event]) }
                } label: {
                    VStack(spacing: 1) {
                        if model.pending?.item == item.id {
                            ProgressView().controlSize(.small).frame(height: 25)
                        } else if let image = model.icons[item.id] {
                            Image(uiImage: image).resizable().interpolation(.high)
                                .scaledToFit().frame(width: 26, height: 26)
                        }
                        Text(verbatim: item.label)
                            .font(model.icons[item.id] == nil ? .caption.weight(.medium) : .caption2.weight(.medium))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(item.selected ? Color.accentColor : .primary)
                    .frame(minWidth: 44, idealWidth: vertical ? 44 : 66, maxWidth: vertical ? 44 : 66,
                           minHeight: 44, maxHeight: 44)
                    .background {
                        if item.selected { Capsule().fill(.tint.opacity(0.17)).padding(2) }
                    }
                    .contentShape(.rect)
                }
                .accessibilityLabel(Text(verbatim: item.label))
                .accessibilityAddTraits(item.selected ? .isSelected : [])
            }
        }
        .disabled(model.pending != nil)
        .buttonStyle(.plain)
        .padding(2)
        .glassEffect(.regular, in: .capsule)
    }
}
