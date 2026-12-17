import SwiftUI

private struct MacIcon: View {
    let app: DesktopApp
    let model: DesktopApps
    let size: CGFloat

    var body: some View {
        Group {
            if let image = model.icons[app.id] {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Text(verbatim: String(app.name.prefix(1)))
                    .font(.system(size: size * 0.52, weight: .semibold, design: .rounded))
                    .frame(width: size * 0.84, height: size * 0.84)
                    .background(.regularMaterial, in: .rect(cornerRadius: size * 0.22))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct AppStackButton: View {
    let model: DesktopApps
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { model.toggle() } label: {
            ZStack {
                if model.expanded {
                    Image(systemName: "chevron.down").font(.body.weight(.semibold))
                } else if model.apps.isEmpty {
                    Image(systemName: "square.stack.3d.up.fill")
                } else {
                    ForEach(Array(model.stack.enumerated().reversed()), id: \.element.id) { index, app in
                        MacIcon(app: app, model: model, size: 34 - CGFloat(index) * 4)
                            .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                            .offset(x: CGFloat(index) * 5 - 3, y: 2 - CGFloat(index) * 3)
                    }
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .snappy, value: model.expanded)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.expanded ? "Close" : "Switch Apps")
        .accessibilityValue(Text(verbatim: model.apps.first(where: \.front)?.name ?? ""))
    }
}

struct DesktopAppShelf: View {
    let model: DesktopApps
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            if model.apps.isEmpty {
                if model.loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Button("Try Again", systemImage: "arrow.clockwise") { model.refresh() }
                        .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(model.apps) { app in
                            MacAppButton(app: app, model: model)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .scrollDisabled(model.preview != nil)
            }
            Divider().frame(height: 24)
            Button { model.openAll() } label: {
                Image(systemName: "square.grid.3x3.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("All Apps")
        }
        .buttonStyle(.plain)
        .frame(height: 44)
        .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
        .clipped()
    }
}

private struct MacAppButton: View {
    let app: DesktopApp
    let model: DesktopApps
    var pinned = false

    var body: some View {
        Button { model.activate(app, pinned: pinned) } label: {
            MacIcon(app: app, model: model, size: 38)
                .padding(.bottom, 4)
                .frame(width: 44, height: 44)
                .background(app.front ? Color.accentColor.opacity(0.13) : .clear, in: .rect(cornerRadius: 12))
                .overlay(alignment: .bottom) {
                    if app.front { Capsule().fill(.tint).frame(width: 12, height: 3) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: app.name))
        .accessibilityAddTraits(app.front ? .isSelected : [])
        .accessibilityHint("Touch and hold to show windows.")
        .accessibilityAction(named: Text("Windows")) { model.showWindows(app, pinned: pinned) }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.36)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                .onChanged { value in
                    if case .second(true, let drag) = value {
                        if model.preview?.id != app.id { model.showWindows(app, pinned: pinned) }
                        if let drag { model.hover(drag.location) }
                    }
                }
                .onEnded { value in
                    if case .second(true, let drag?) = value { model.endDrag(drag.location) }
                }
        )
    }
}

// 上方固定前三个常用应用，其余应用在下方滚动。留出两侧中段，避免灵动岛遮住按钮。
struct CodingToolRail: View {
    let model: DesktopApps

    var body: some View {
        let tools = model.codingTools
        VStack(spacing: 0) {
            ForEach(tools.prefix(3)) { app in
                MacAppButton(app: app, model: model, pinned: true)
            }
            Spacer(minLength: 0)
            if tools.count > 3 {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(tools.dropFirst(3)) { app in
                            MacAppButton(app: app, model: model, pinned: true)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollBounceBehavior(.basedOnSize)
                .scrollDisabled(model.preview != nil)
                .frame(width: 48)
                .frame(minHeight: 44, maxHeight: 88)
                .layoutPriority(1)
            }
        }
    }
}

// 浮在视频上，展开和收起时都不改变发给 Mac 的画布尺寸。
struct ActivationStatus: View {
    @Bindable var model: DesktopApps

    var body: some View {
        ZStack {
            if model.activating != nil && model.preview == nil {
                ProgressView().padding().background(.regularMaterial, in: Circle())
            }
        }
        .task(id: model.selectionRevision) {
            guard model.activating != nil else { return }
            let request = model.selectionRevision
            do { try await Task.sleep(for: .seconds(model.launching ? 15 : 4)) } catch { return }
            model.activationTimedOut(request)
        }
        .sheet(isPresented: Binding(get: { model.libraryRequest != nil }, set: { if !$0 { model.dismissLibrary() } })) {
            AppLibrarySheet(model: model)
        }
        .alert("Can’t Confirm App Switch", isPresented: $model.activationFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            if model.launching {
                Text("Check whether the app opened or needs your attention on the Mac.")
            } else {
                Text("Check the active window on your Mac before sending text.")
            }
        }
    }
}

struct DesktopAppOverlay: View {
    @State private var proposedMoves: [Int] = []
    let model: DesktopApps
    let landscape: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.expanded {
                Color.clear.contentShape(Rectangle()).onTapGesture {
                    if model.preview == nil { model.close() } else { model.dismissPreview() }
                }
                .accessibilityHidden(true)
                VStack(spacing: 8) {
                    if let app = model.preview {
                        windowDeck(app)
                            .transition(.opacity)
                    }
                    if landscape {
                        DesktopAppShelf(model: model)
                            .padding(6)
                            .background(.regularMaterial, in: .capsule)
                    }
                }
                .padding(10)
                .frame(maxWidth: 680)
            }
        }
        .onChange(of: model.preview?.id) { proposedMoves = [] }
        .animation(reduceMotion ? nil : .snappy, value: model.preview?.id)
        .sensoryFeedback(.selection, trigger: model.highlighted)
        .sensoryFeedback(.impact(weight: .light), trigger: model.preview?.id) { _, value in value != nil }
        .task(id: model.selectionRevision) {
            guard model.selectionRevision > 0, !model.confirmsActivation else { return }
            // 等 Mac 完成前台切换，再更新收起时的图标顺序。
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            if !model.expanded { model.refresh() }
        }
        .task(id: model.revision) {
            let request = model.revision
            guard model.loading else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            model.timedOut(request)
        }
    }

    private func windowDeck(_ app: DesktopApp) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                MacIcon(app: app, model: model, size: 26)
                Text(verbatim: app.name).font(.headline).lineLimit(1)
                Spacer()
                if !model.loading, !model.failed, model.movableIDs.count > 1 {
                    Button("Move All Here") { proposedMoves = model.movableIDs }
                        .confirmationDialog("Move This App’s Windows Here?", isPresented: Binding(
                            get: { !proposedMoves.isEmpty },
                            set: { if !$0 { proposedMoves = [] } }
                        ), titleVisibility: .visible, presenting: proposedMoves) { ids in
                            Button("Move All Here") { model.moveHere(ids) }
                            Button("Cancel", role: .cancel) {}
                        } message: { _ in
                            Text("Movable windows on other displays will move to this display. Towa restores them when you disconnect unless you move or resize them.")
                        }
                }
                Button { model.dismissPreview() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Close")
            }
            .padding(.horizontal, 10)
            if model.loading {
                ProgressView().frame(height: 76)
            } else if model.failed || model.windows.isEmpty {
                VStack(spacing: 8) {
                    if model.moveFailed {
                        Text("Some windows couldn’t be moved.").font(.subheadline)
                    } else if model.raiseFailed {
                        Text("Can’t confirm the selected window is visible. It may be in another Space on your Mac.")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    } else {
                        Text(model.failed ? "Windows Unavailable" : "No Open Windows").font(.subheadline)
                    }
                    Button("Try Again") { model.showWindows(app) }
                }.frame(minHeight: 72)
            } else {
                let request = model.previewRequest
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(model.windows) { window in
                            VStack(spacing: 4) {
                                windowButton(window, app: app)
                                if window.canMoveHere {
                                    Button("Move Here", systemImage: "rectangle.portrait.and.arrow.forward") {
                                        model.moveHere([window.id])
                                    }
                                    .font(.subheadline)
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
                .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
                    model.watch(ids, request: request)
                }
                .onDisappear { model.watch([], request: request) }
            }
        }
        .padding(.bottom, 12)
        .background(.regularMaterial, in: .rect(cornerRadius: 24))
        .accessibilityAction(.escape) { model.dismissPreview() }
    }

    private func windowButton(_ window: DesktopWindow, app: DesktopApp) -> some View {
        let selected = model.highlighted == window.id
        return Button { model.raise(window.id) } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                    if let image = model.pictures[window.id] {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        MacIcon(app: app, model: model, size: 42)
                    }
                }
                .frame(height: landscape ? 84 : 106)
                .clipShape(.rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
                }
                HStack(spacing: 4) {
                    if window.front { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
                    if window.minimized { Image(systemName: "minus.rectangle") }
                    if window.fullScreen == true {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .accessibilityLabel("Full Screen")
                    }
                    if window.elsewhere { Image(systemName: "display.2") }
                    Text(verbatim: window.title.isEmpty ? app.name : window.title)
                        .lineLimit(1).truncationMode(.middle)
                }.font(.caption)
            }
            .frame(width: landscape ? 146 : 158)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                model.setFrame($0, for: window.id)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(window.front ? .isSelected : [])
    }
}

private struct AppLibrarySheet: View {
    let model: DesktopApps
    @State private var query = ""

    var body: some View {
        NavigationStack {
            Group {
                if let items = model.installed {
                    if items.isEmpty {
                        ContentUnavailableView {
                            Label("Can’t Load Apps", systemImage: "square.grid.3x3")
                        } description: {
                            Text("Towa looks in the Applications folders for macOS, all users, and your account.")
                        } actions: {
                            Button("Try Again") { model.openAll() }
                        }
                    } else {
                        results(items.filter { $0.matches(query) })
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("All Apps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { model.dismissLibrary() }
                }
            }
            .searchable(text: $query, prompt: "Search Mac Apps")
            .task(id: model.libraryRequest) {
                guard let request = model.libraryRequest else { return }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                model.libraryTimedOut(request)
            }
        }
    }

    private func results(_ items: [InstalledApp]) -> some View {
        List {
            Section {
                ForEach(items) { item in
                    Button { model.launch(item) } label: {
                        HStack(spacing: 12) {
                            Group {
                                if let icon = model.icons[item.id] ?? model.libraryIcons[item.id] {
                                    Image(uiImage: icon).resizable().scaledToFit()
                                } else {
                                    Image(systemName: "app.dashed").font(.title).foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 40, height: 40)
                            .accessibilityHidden(true)
                            VStack(alignment: .leading) {
                                Text(verbatim: item.name).font(.body)
                                Text(verbatim: item.bundle).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.apps.contains(where: { $0.id == item.id }) {
                                Text("Running").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .task(id: item.id) {
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                        model.loadIcon(item)
                    }
                }
            } footer: {
                if !items.isEmpty {
                    Text("Towa looks in the Applications folders for macOS, all users, and your account.")
                }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .overlay { if items.isEmpty { ContentUnavailableView.search(text: query) } }
    }
}
