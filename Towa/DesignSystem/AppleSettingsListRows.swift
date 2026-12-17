import SwiftUI

// 系统列表行（2026-11-22「专注模式」「Apple 账户」「设备信息」截图）：行高、内边距、分隔线、箭头与底色全交给系统 `Form`，
// 这里只定行首放什么、文字列几行、行尾显示什么。调用点放进 `Form` 的 `Section`；可点的行外面包 `NavigationLink`，
// 不加 `ButtonStyle`。行首图标与产品图都是插槽，由调用点给。

/// 符号行（IS-C29，「专注模式」）：行首是不带底色块的彩色 SF Symbol，右侧可带一个灰色状态值（「打开」「设置」）。
/// 符号用 medium 档：`Form` 里 `Label` 的图标默认是 large，比来源大一圈（月亮 21 对 16pt）。
struct AppleSettingsSymbolRow: View {
    let title: Text
    let systemName: String
    let tint: Color
    var value: Text?

    var body: some View {
        AppleSettingsSystemRow(title: title, value: value) {
            Image(systemName: systemName)
                .imageScale(.medium)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
        }
    }
}

/// 图标块行（IS-C30，「Apple 账户」「设备信息」）：行首 28pt 图标块或 App 图标，标题下可带一行灰色副标题（账户邮箱），
/// 右侧可带灰色值（「5 GB」「3位成员」「打开」）。副标题与值通常不同时出现。
struct AppleSettingsTileRow<Icon: View>: View {
    let title: Text
    var subtitle: Text?
    var value: Text?
    @ViewBuilder let icon: Icon

    var body: some View {
        AppleSettingsSystemRow(title: title, subtitle: subtitle, value: value) {
            icon
                .frame(width: AppleSettingsDesign.Icon.tileSize, height: AppleSettingsDesign.Icon.tileSize)
                .accessibilityHidden(true)
        }
    }
}

/// 设备行（IS-C31，「Apple 账户」设备列表、iCloud「所有设备备份」）：行首是设备产品图，槽位 36×38、比图标块宽，
/// 图按比例缩进槽里；标题是设备名，下面一行灰色型号（「此iPhone Air」标出本机），右侧可带灰色值（备份大小）。
struct AppleSettingsDeviceRow<Picture: View>: View {
    let name: Text
    var model: Text?
    var value: Text?
    @ViewBuilder let picture: Picture

    var body: some View {
        AppleSettingsSystemRow(title: name, subtitle: model, value: value) {
            picture
                .frame(width: AppleSettingsDesign.DeviceRow.imageWidth, height: AppleSettingsDesign.DeviceRow.imageHeight)
                .accessibilityHidden(true)
        }
    }
}

/// 设备页头（IS-C32，「设备信息」）：表格上方居中一张产品图，下面设备名与灰色型号两行，不带卡片。
/// 放进 `Form` 第一个 `Section` 当唯一一行，行底色设为透明，这一组挂 `.listSectionSpacing(.compact)`，
/// 型号到下面卡片的距离才接近来源（默认间距多出约 16pt）。
struct AppleSettingsDeviceHeader<Picture: View>: View {
    let name: Text
    var model: Text?
    @ViewBuilder let picture: Picture

    var body: some View {
        let header = AppleSettingsDesign.DeviceHeader.self
        VStack(spacing: 0) {
            picture
                .frame(height: header.imageHeight)
                .accessibilityHidden(true)
                .padding(.bottom, header.imageToName)
            name
                .font(AppleSettingsDesign.Typography.rowTitle)
                .accessibilityAddTraits(.isHeader)
            model?
                .font(AppleSettingsDesign.Typography.rowSubtitle)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}

/// 值行（IS-C33，「关于本机」「设备信息」）：只展示、不交互，不带箭头。标题在左，灰色值在行尾；
/// 值一行放不下（EID 这类 32 位编号）就换到标题下面，成为 subheadline 灰色第二行，整串不截断。
/// 要可点（「运营商锁 SIM 卡已锁 >」）时由调用点包 `NavigationLink`。
struct AppleSettingsValueRow: View {
    let title: Text
    let value: Text

    var body: some View {
        ViewThatFits(in: .horizontal) {
            LabeledContent {
                value
                    .lineLimit(1)
            } label: {
                title
            }
            VStack(alignment: .leading, spacing: 0) {
                title
                value
                    .font(AppleSettingsDesign.Typography.rowSubtitle)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

/// 三种行共用的拼法：系统 `Label` 管行首与文字列的对齐，`LabeledContent` 把值推到行尾。
private struct AppleSettingsSystemRow<Icon: View>: View {
    let title: Text
    var subtitle: Text?
    var value: Text?
    @ViewBuilder let icon: Icon

    var body: some View {
        LabeledContent {
            if let value {
                value
            }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 0) {
                    title
                    subtitle?
                        .font(AppleSettingsDesign.Typography.rowSubtitle)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                icon
            }
        }
    }
}
