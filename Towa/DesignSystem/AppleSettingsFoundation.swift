import SwiftUI

extension View {
    /// iOS 设置的根入口：页面底是系统分组背景。字体、文字色、tint 与系统同值，不在这里改。浅深跟随系统，深色未取样。
    func appleSettingsFoundation() -> some View {
        background(AppleSettingsDesign.Surface.canvas)
    }

    /// 卡片表面：白底、continuous 26.25 圆角裁切，无描边无投影；不加内边距，卡内内容自己留 `cardPadding`。
    func appleSettingsCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: AppleSettingsDesign.Radius.card, style: AppleSettingsDesign.Radius.style)
        return background(AppleSettingsDesign.Surface.card)
            .clipShape(shape)
            .containerShape(shape)
    }

    /// 自绘页面内容到屏幕左右边缘的距离。系统 `Form` / `List` 自带边距，不要再挂。
    func appleSettingsPageMargins() -> some View {
        padding(.horizontal, AppleSettingsDesign.Spacing.pageMargin)
    }
}

/// 卡内的一道细线：1/3pt 系统分隔线色，铺满所在容器的宽度。
struct AppleSettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(AppleSettingsDesign.Surface.separator)
            .frame(height: AppleSettingsDesign.Surface.separatorHeight)
            .accessibilityHidden(true)
    }
}

/// 设置项的彩色图标块（E-217 Auto-Lock、E-113 原因卡、E-220 主屏幕与锁屏）：实心底色圆角方块，白色 SF Symbol 居中。
struct AppleSettingsIconTile: View {
    let systemName: String
    let tint: Color
    var size: CGFloat = AppleSettingsDesign.Icon.tileSize

    var body: some View {
        RoundedRectangle(cornerRadius: size * AppleSettingsDesign.Radius.iconTileRatio, style: AppleSettingsDesign.Radius.style)
            .fill(tint)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: systemName)
                    .font(.body.weight(.semibold))
                    .imageScale(.small)
                    // playbook-lint:disable-next-line swift-fixed-monochrome-in-view
                    // reason: guaranteed brand-surface，白色符号压在固定的彩色图标块上，深浅外观下块色不变
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

#Preview {
    VStack(spacing: 12) {
        HStack(spacing: AppleSettingsDesign.Icon.tileToText) {
            AppleSettingsIconTile(systemName: "lock.fill", tint: AppleSettingsDesign.Palette.selected)
            Text(verbatim: "自动锁定")
            Spacer()
        }
        .padding(AppleSettingsDesign.Spacing.cardPadding)
        .appleSettingsCard()
        AppleSettingsDivider()
    }
    .appleSettingsPageMargins()
    .frame(maxHeight: .infinity)
    .appleSettingsFoundation()
}
