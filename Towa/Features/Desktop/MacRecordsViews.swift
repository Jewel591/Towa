import SwiftUI

/// 一台已配对 Mac 的详情页，对照 iOS 设置里蓝牙设备的详情页：页头是产品图与设备名，
/// 下面依次是连接、状态与配对时间、保存的地址、最近的会话，最后是隐藏与忘记。
/// 这台 Mac 的全部管理入口都在这一页，主页与设置不再各放一份。
struct MacDetailView: View {
    let host: String
    let records: MacRecordsModel
    let model: String
    let online: Bool
    let hidden: Bool
    /// 正在与某台 Mac 建立连接时，不再发起另一次。
    let busy: Bool
    let connect: () -> Void
    let connectAddress: (DirectTarget) -> Void
    let setHidden: (Bool) -> Void
    @State private var forgetting = false
    @State private var viewer: (pairing: MacPairing, id: String)?
    @Environment(\.dismiss) private var dismiss

    private var pairing: MacPairing? { records.pairings.first { $0.host == host } }
    private var addresses: [DirectTarget] {
        records.direct.targets(paired: records.pairings).filter { $0.account == host }
    }

    var body: some View {
        let sessions = records.sessions(for: pairing)
        let addresses = addresses
        let family = MacShape.family(model)
        let currentPairing = records.pairingsUnavailable ? nil : pairing
        List {
            Section {
                AppleSettingsDeviceHeader(name: Text(verbatim: host),
                                          model: family.isEmpty ? nil : Text(verbatim: family)) {
                    MacArtwork(host: host, model: model, animated: false, slot: true)
                        .aspectRatio(36 / 38, contentMode: .fit)
                        .opacity(online ? 1 : 0.45)
                }
            }
            .listRowBackground(Color.clear)
            .listSectionSpacing(.compact)

            Section {
                Button("Connect") {
                    if online { connect() } else if let first = addresses.first { connectAddress(first) }
                }
                .disabled(busy || !(online || !addresses.isEmpty))
                AppleSettingsValueRow(title: Text("Status"), value: online ? Text("Available") : Text("Offline"))
                if let pairedAt = pairing?.pairedAt {
                    AppleSettingsValueRow(title: Text("Paired"),
                                          value: Text(pairedAt, format: .dateTime.year().month().day()))
                }
                if let viewer, viewer.pairing == currentPairing {
                    AppleSettingsValueRow(title: Text("Device ID on This Mac"),
                                          value: Text(verbatim: viewer.id).monospaced())
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(Text(verbatim: viewer.id.map(String.init).joined(separator: " ")))
                }
            } footer: {
                if let viewer, viewer.pairing == currentPairing {
                    Text("Match this ID in Towa on your Mac under Settings → Devices.")
                }
                if !online && addresses.isEmpty {
                    Text("To connect, open Towa on this Mac and join the same network.")
                }
            }

            if !addresses.isEmpty {
                Section {
                    ForEach(addresses) { target in
                        Button { connectAddress(target) } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: target.id).foregroundStyle(Color.primary)
                                    if target.address.isTailscale {
                                        Text(verbatim: "Tailscale").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } icon: { Image(systemName: "network") }
                        }
                        .disabled(busy)
                        .swipeActions {
                            Button("Forget Address", role: .destructive) { records.direct.forget(address: target.id) }
                        }
                    }
                } header: {
                    Text("Addresses")
                } footer: {
                    Text("Use an address when this Mac isn’t found on your network.")
                }
            }

            Section("Recent Sessions") {
                if sessions.isEmpty {
                    Text("No sessions yet").foregroundStyle(.secondary)
                }
                ForEach(sessions.prefix(5)) { session in
                    MacSessionRow(session: session)
                }
                if sessions.count > 5 {
                    NavigationLink("All Sessions") { MacActivityList(host: host, records: records) }
                }
            }

            Section {
                Button(hidden ? "Show in Mac List" : "Hide from Mac List") { setHidden(!hidden) }
            }
            Section {
                Button("Forget This Mac", role: .destructive) { forgetting = true }
                    .confirmationDialog("Forget This Mac?", isPresented: $forgetting, titleVisibility: .visible) {
                        Button("Forget This Mac", role: .destructive) {
                            if records.forget(host: host) { dismiss() }
                        }
                    } message: {
                        Text("To connect to this Mac again, you’ll need the pairing code shown on your Mac. Session history is kept.")
                    }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(Text(verbatim: host))
        .toolbarTitleDisplayMode(.inline)
        .onAppear { records.reload() }
        .task(id: currentPairing) {
            viewer = nil
            guard let currentPairing, let id = await records.viewerID(for: currentPairing) else { return }
            viewer = (currentPairing, id)
        }
    }
}

/// 一台 Mac 的全部会话。年份分组头 headline 次要色、
/// 行内上下各 17、图标列宽 32、图标到文字 12、分隔线从文字左端起，导航副标题是设备名。
struct MacActivityList: View {
    let host: String
    let records: MacRecordsModel

    var body: some View {
        List {
            ForEach(records.years(host: host)) { year in
                Section {
                    ForEach(year.sessions) { session in
                        MacSessionRow(session: session)
                    }
                } header: {
                    Text(verbatim: String(year.year))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("All Sessions")
        .navigationSubtitle(Text(verbatim: host))
        .toolbarTitleDisplayMode(.inline)
    }
}

struct MacSessionRow: View {
    let session: MacSession

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "inset.filled.rectangle.and.person.filled")
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(session.live ? Color.accentColor : Color.secondary)
                .frame(width: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(session.startedAt, format: .dateTime.month().day().hour().minute())
                    .font(.headline)

                HStack(spacing: 6) {
                    if session.live { LiveSessionDot() }
                    summary
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }

            Spacer(minLength: 0)
        }
        .listRowInsets(EdgeInsets(top: 17, leading: 20, bottom: 17, trailing: 20))
        .accessibilityElement(children: .combine)
    }

    private var summary: Text {
        if session.live { return Text("Desktop session in progress") }
        let length = session.duration.formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2))
        return Text("Desktop session for \(length)")
    }
}

/// 进行中会话的状态点，直径 10。来源用屏幕共享的功能色，这里换成 App 强调色。
private struct LiveSessionDot: View {
    var body: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}
