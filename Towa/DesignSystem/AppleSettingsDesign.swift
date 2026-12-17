import SwiftUI
import UIKit

/// iOS 设置设计系统的基础取值：状态色、字阶、间距、圆角、表面，以及电池页各组件的参数。
///
/// 取值来自 2026-10-28 Fielding 快照「电池」模块九张原生截图（iPhone Air，iOS 27.2，浅色，1260 × 2736）：
/// E-002、E-003、E-004、E-113、E-217–E-221，另加「iPhone 储存空间」E-044。本目录是唯一真相源；
/// 未取样的格写在同目录 `README.md`，逐项读数在 `Research/`。
///
/// 只依赖 SwiftUI / UIKit，整个 `AppleSettings/` 目录复制到别的项目即可编译。
/// 根入口挂 `.appleSettingsFoundation()`，其余取值在调用点按用途名引用。
// Towa 的 `Palette.swift` 把 13 个预设色覆盖为主 actor 隔离的同名属性，这里随工程默认隔离，不标 nonisolated。
enum AppleSettingsDesign {
    /// 状态色：全部是 SwiftUI 系统色，深浅色由系统给。截图的 P3 读数换算回 sRGB 与 iOS 26 起的系统色一致
    /// （绿 52/199/89、橙 255/141/40、蓝 0/136/255），P3 数值看起来更淡只是色域换算，不是另调的色。
    /// 红、黄只各有一根柱的样本，读数偏浅约 0.05，按同一来源判为系统色，见 `Research/Color.md`。
    enum Palette {
        /// 充电绿：闪电图标、「已充满电」、电量条填充右端、充电底带顶条（E-002、E-003）。
        static let charging = Color.green
        /// 偏高橙：警示图标、偏高的百分比、今天与选中柱的上端、原因卡「后台」图标块（E-002、E-003、E-113）。
        static let elevated = Color.orange
        /// 选中蓝：选中柱上端、选中标注、原因卡「后台定位服务」图标块、链接（E-113、E-218、E-221）。
        static let selected = Color.blue
        /// 低电量红：每小时电量图里电量低于 20% 的柱（E-003、E-218）。
        static let lowBattery = Color.red
        /// 低电量模式黄：每小时电量图里低电量模式下的柱（E-218）。
        static let lowPowerMode = Color.yellow

        /// 已开启 / 同步中绿：iCloud 状态点（「● 已存至 iCloud」「● 正在同步你的照片」）与「储存空间」行内用量条（E-072、E-224）。
        /// 读数与充电绿同为 P3 101/196/102，同一个系统绿，按用途另起名字。
        static let active = Color.green
        /// 破坏性操作行（「关闭并删除照片」「关闭并从 iCloud 上删除」，E-222、E-227）。
        static let destructive = Color.red

        static let all: [(name: String, system: String, color: Color)] = [
            ("charging", ".green", charging), ("elevated", ".orange", elevated), ("selected", ".blue", selected),
            ("lowBattery", ".red", lowBattery), ("lowPowerMode", ".yellow", lowPowerMode),
            ("active", ".green", active), ("destructive", ".red", destructive),
        ]
    }

    /// iCloud 储存空间分段条的五档绿（E-073、E-222、E-223）：分类固定对应一档，家庭最深、其他最浅。
    /// 高亮某一类时其余段换成 `muted`（E-222 只亮「iCloud 照片」，E-223 只亮「备份」）。读数是 P3 原值。
    enum StorageColor {
        static let family = Color(.displayP3, red: 48 / 255, green: 110 / 255, blue: 62 / 255)
        static let photos = Color(.displayP3, red: 78 / 255, green: 174 / 255, blue: 88 / 255)
        static let drive = Color(.displayP3, red: 140 / 255, green: 193 / 255, blue: 119 / 255)
        static let backup = Color(.displayP3, red: 194 / 255, green: 221 / 255, blue: 183 / 255)
        static let other = Color(.displayP3, red: 225 / 255, green: 238 / 255, blue: 215 / 255)
        static let muted = Color(.displayP3, red: 220 / 255, green: 220 / 255, blue: 222 / 255)

        static let all: [(name: String, color: Color, note: String)] = [
            ("family", family, "家庭"), ("photos", photos, "iCloud 照片"), ("drive", drive, "iCloud 云盘"),
            ("backup", backup, "备份"), ("other", other, "其他"), ("muted", muted, "高亮某类时的其余段"),
        ]
    }

    /// 「iPhone 储存空间」顶卡分段条的五个分类色（E-044、2026-11-22 截图）：按存储类别固定对应，读数是 P3 原值。
    enum DeviceStorageColor {
        static let apps = Color(.displayP3, red: 234 / 255, green: 75 / 255, blue: 70 / 255)
        static let photos = Color(.displayP3, red: 239 / 255, green: 146 / 255, blue: 67 / 255)
        static let mail = Color(.displayP3, red: 247 / 255, green: 206 / 255, blue: 70 / 255)
        static let system = Color(.displayP3, red: 174 / 255, green: 174 / 255, blue: 177 / 255)
        static let systemData = Color(.displayP3, red: 199 / 255, green: 199 / 255, blue: 203 / 255)

        static let all: [(name: String, color: Color, note: String)] = [
            ("apps", apps, "应用程序"), ("photos", photos, "照片"), ("mail", mail, "邮件"),
            ("system", system, "iOS"), ("systemData", systemData, "系统数据"),
        ]
    }

    /// 柱的渐变：上端是状态色，往下转到另一端（E-002 首页橙柱向下变浅；详情页橙柱向下转黄、蓝柱向下转青，E-003、E-218）。
    enum Gradient {
        /// 首页（E-002）：橙柱底端 #F4B67B。
        static let elevatedFaded = Color(.displayP3, red: 0.957, green: 0.714, blue: 0.482)
        /// 详情页（E-003、E-113）：橙柱底端转黄 #F5C144。
        static let elevatedWarm = Color(.displayP3, red: 0.961, green: 0.757, blue: 0.267)
        /// 详情页（E-218、E-221）：蓝柱底端转青 #4DABF8。
        static let selectedCool = Color(.displayP3, red: 0.302, green: 0.671, blue: 0.973)
        /// 往天的深灰柱：上 #B2B2B5 → 下 #CDCED1（E-218）。
        static let pastTop = Color(.displayP3, red: 0.698, green: 0.698, blue: 0.710)
        static let pastBottom = Color(.displayP3, red: 0.804, green: 0.808, blue: 0.820)
    }

    /// 字阶：全部系统预设字阶。大号读数用 SF Pro Rounded（`design: .rounded`），其余 SF Pro，汉字回退苹方。
    /// 取值来自专属 Air 模拟器 Text Style Atlas + guess-text-style（E-002、E-003、E-004、E-113、E-217、E-219、E-221），见 Research/Typography.md。
    enum Typography {
        /// 页首大号电量的数字（「100」「39」，E-002、E-217）。
        static let headlineNumber = Font.system(.largeTitle, design: .rounded, weight: .semibold)
        /// 页首大号电量的「%」。
        static let headlineUnit = Font.system(.callout, design: .rounded, weight: .semibold)
        /// 电量条上方的状态行（「已充满电」「Last Charged to 66%:」）。
        static let status = Font.footnote.weight(.semibold)
        /// 状态行右端的读数（「100%」）与上次充电时间，次要色。
        static let statusValue = Font.footnote.weight(.semibold)
        /// 图表卡标题行的结论句（「截至22:04，今天使用电量比往常多。」）。
        static let sentence = Font.subheadline.weight(.semibold)
        /// 「平均 / 今天」的标签。
        static let comparisonLabel = Font.footnote.weight(.semibold)
        /// 「平均 / 今天」的数值（「29」「51」），单位「%」小一档。
        static let comparisonNumber = Font.system(.title2, design: .rounded, weight: .semibold)
        static let comparisonUnit = Font.system(.subheadline, design: .rounded, weight: .semibold)
        /// 两列时长格的标签（「屏幕活跃」「后台」），次要色。字号同 footnote，字重提一档到 medium
        static let durationLabel = Font.footnote.weight(.medium)
        /// 两列时长格的数值（「10小时27分钟」），数字与单位同字阶。
        static let durationValue = Font.system(.title2, design: .rounded, weight: .medium)
        /// 选中态标注的数值（「51%」「38%」）与日期。
        static let selectionValue = Font.system(.title, design: .rounded, weight: .medium)
        static let selectionDate = Font.callout.weight(.medium)
        /// 柱图下的星期、图例与刻度值。
        static let axis = Font.caption2
        /// 卡外灰色小标题分区头（「每日用量」「充电上限」）。
        static let sectionTitle = Font.headline
        /// 卡内灰色小标题：用量列表卡顶（E-003、E-219「App电池用量」）与图表卡里接列表的那一行（E-002「App和系统活动」）。
        static let cardCaption = Font.subheadline.weight(.medium)
        static let cardCaptionEmphasized = Font.subheadline.weight(.semibold)
        /// 黑色段落标题分区头（「App和系统活动用量」）与它下面的灰色说明。
        static let prominentSectionTitle = Font.headline
        static let prominentSectionSubtitle = Font.subheadline
        /// 列表与卡片：行标题 body、副标题 subheadline 次要色、行尾百分比 body Medium。
        static let rowTitle = Font.body
        static let rowSubtitle = Font.subheadline
        static let rowValue = Font.body.weight(.medium)
        /// 用量条后的时长（「43分钟」「16秒」），三级文字色（读数 #C5C5C6）。
        static let usageBarValue = Font.footnote
        /// 「最常使用」分区头 body Medium、右端「显示类别」headline（样张用，Text Style Atlas 核对）。
        static let actionSectionTitle = Font.body.weight(.medium)
        static let actionSectionButton = Font.headline
        /// 原因卡与说明块的小标题（「后台」「关于活动」）。
        static let cardTitle = Font.body.weight(.medium)
        /// 原因卡正文（E-113）。
        static let reasonDetail = Font.callout
        /// 页尾说明段的正文与链接（E-221）。
        static let explainerBody = Font.body
        /// 刻度滑杆的档位标签（「80%」…「100%」），当前档主文字色，其余次要色，字重相同。
        static let sliderLabel = Font.footnote.weight(.semibold)

        // iCloud 阶段（E-072–E-074、E-177、E-205、E-222–E-228），同一套 Atlas 闭环，见 Research/Typography.md。
        /// 页首两行大标题（「iCloud 由云上贵州运营」主文字色、「廖林」次要色，E-072）。
        static let pageTitle = Font.title.weight(.bold)
        /// 内容区里的小页标题（「已完成和移除的项目」，E-224）。
        static let compactPageTitle = Font.title3.weight(.bold)
        /// 功能说明头与居中说明卡的标题（「iCloud照片」「iCloud云备份」「高级数据保护」，E-074、E-226、E-177）。
        static let featureTitle = Font.title2.weight(.bold)
        /// 介绍页标题（「网页版 iCloud」「iCloud 共享照片图库」，E-225、E-228）与它下面的 title2 灰色导语。
        static let introTitle = Font.title.weight(.bold)
        static let introBody = Font.title2
        /// 欢迎页居中大标题（「欢迎在新 iPhone 上使用 iCloud」，E-205）。
        static let welcomeTitle = Font.largeTitle.weight(.bold)
        /// 储存空间条的图例（「家庭 47%」，E-073）。
        static let legend = Font.caption2
        /// iPhone 储存空间顶卡的图例与轨道里的剩余容量（「应用程序」「175.1 GB」，E-044），主文字色。
        static let deviceStorageLegend = Font.footnote
        static let deviceStorageFree = Font.footnote
        /// 服务格的名称与状态（「照片」「关闭」「998.3 KB」，E-072）。
        static let tileTitle = Font.subheadline.weight(.semibold)
        static let tileStatus = Font.subheadline
        /// 推荐卡标题与卡底蓝色动作（「检查你的照片和视频」「检查照片与视频」，E-222、E-224）。
        static let recommendationTitle = Font.headline
        /// 储存空间推荐版式操作行说明卡的灰色说明（「释放3.16 GB储存空间。…」，E-044、2026-11-22），比电池页的 subheadline 大一档。
        static let actionNoteRecommendation = Font.callout
        /// 状态点后的状态文字（「正在同步你的照片」，E-224）。
        static let statusText = Font.subheadline.weight(.medium)
        /// 居中说明卡的双列条目（「设备备份」，E-177）。
        static let heroGridItem = Font.footnote
    }

    /// 自绘布局的间距。
    enum Spacing {
        /// 卡片左右缘距屏幕边 20pt（60px，九张截图一致）。
        static let pageMargin: CGFloat = 20
        /// 卡内文字距卡左右 20pt：E-002 首卡、E-003、E-113、E-217、E-221 墨迹左缘 40–41。
        static let cardPadding: CGFloat = 20
        /// 首页「每日用量」卡（E-002）例外地只留 16：结论句、平均读数与列表图标左缘都在 36.3–37。
        static let compactCardPadding: CGFloat = 16
        /// 操作行说明卡（E-217）那一行的上下：28pt 图标距卡顶 15、距细线 14。
        static let actionRowVerticalPadding: CGFloat = 14.5
        /// 细线下说明段的上下：细线到墨迹 14.7、墨迹到卡底 17（E-217）。
        static let actionNoteTop: CGFloat = 11.5
        static let actionNoteBottom: CGFloat = 16
        /// 卡与卡之间（不带分区头）36：E-217 电量卡底 255.4 到 Auto-Lock 卡顶 291。
        static let sectionGap: CGFloat = 36
        /// 卡底到下一组分区头行框顶 28：墨迹距 32，扣 17pt 行框上沿约 4。
        static let headerGap: CGFloat = 28
        /// 卡片网格的卡间距，横竖都是 8（2026-11-22「专注模式过滤条件」：卡宽 190.2、两列间隔 8、行距 118.1 − 卡高 110）。
        static let gridGap: CGFloat = 8
        /// 卡外分区头到卡顶 6：「每日用量」墨迹底到卡顶 8.3（2026-11-22「电池」截图，921 宽按 420pt 换算）。
        static let sectionHeaderToCard: CGFloat = 6
    }

    /// 圆角。卡片 continuous 26.25：E-217、E-221 三张卡 12 个角逐像素拟合一致（残差 0.15–0.22，circular 约 1.0）。
    /// E-220 是缩小的界面，不能用来量。
    enum Radius {
        static let card: CGFloat = 26.25
        static let style: RoundedCornerStyle = .continuous
        /// 卡里再套一层的小块：iCloud 服务格（E-072）与灰底概览卡（E-205），逐行量角缘拟合约 15。
        static let inset: CGFloat = 15
        /// 彩色图标块（`AppleSettingsIconTile`，22 / 28 / 30 / 40 各档共用）：圆角 = 边长 × 8/30 ≈ 0.267，continuous。
        /// 「主屏幕与锁屏」屏幕活跃原因卡 30pt 块逐像素拟合为 8；系统图标块随边长等比缩放，所以存比例不存定值。
        static let iconTileRatio: CGFloat = 8.0 / 30.0
        /// App 图标（App Store 图标裁切，列表行与 iCloud 服务）：圆角 = 边长 × 0.225（App 图标蒙版比例，未拟合）。
        static let appIconRatio: CGFloat = 0.225
    }

    /// 表面。页面底与卡底都是系统分组背景两层，实测与系统浅色值一致（页面 #F2F2F7、卡白），透传；无描边、无投影。
    enum Surface {
        static let canvas = Color(uiColor: .systemGroupedBackground)
        static let card = Color(uiColor: .secondarySystemGroupedBackground)
        /// 卡内分隔线 #E7E7E8（E-217 读数），1/3pt，即系统 separator 叠在白底上的效果。
        static let separator = Color(uiColor: .separator)
        static let separatorHeight: CGFloat = 1 / 3
    }

    /// 图标块（E-217 Auto-Lock、E-220 主屏幕与锁屏 / 个人热点）：28pt 彩色圆角方块，白色 SF Symbol。
    /// 原因卡的图标块大一号，30pt（E-113）。
    enum Icon {
        static let tileSize: CGFloat = 28
        static let reasonTileSize: CGFloat = 30
        // 圆角见 `Radius.iconTileRatio`（图标块）与 `Radius.appIconRatio`（App 图标）。
        /// 图标块到文字列 12（E-217：图标左缘 40、宽 28、标题左缘 79.7）。
        static let tileToText: CGFloat = 12
    }

    /// 电量条（E-002、E-217）：上方一行状态，下面一根 29/3pt 的胶囊条，填充自左向右由浅到深。
    enum ProgressBar {
        static let height: CGFloat = 29 / 3
        /// 轨道 #DDDDDE（E-217 读数），整条填满时看不见（E-002）。
        static let track = Color(.displayP3, red: 0.867, green: 0.867, blue: 0.871)
        /// 填充左端比右端掺白约 35%（绿 #98D09F → #65C467，灰 #B3B3B6 → #909095）。
        static let leadingWhiteMix: Double = 0.35
        /// E-217 未在充电时的灰色填充右端 #909095。
        static let idleFill = Color(.displayP3, red: 0.565, green: 0.565, blue: 0.584)
        /// 状态行墨迹底到条顶 6.7，扣行框下沿约 4。
        static let statusToBar: CGFloat = 4
        /// 状态行闪电到文字 4（E-002 墨迹 6.8；系统 `Label` 默认偏宽，调用点用 `HStack` 自排）。
        static let iconToStatus: CGFloat = 4
    }

    /// 读数（E-002、E-003、E-217、E-221）。
    enum Stat {
        /// 页首大号数字到「%」1；大号读数行框底到状态行框顶 19/3（E-002 墨迹 17.0）。
        static let headlineUnitGap: CGFloat = 1
        static let headlineToStatus: CGFloat = 19 / 3
        /// 页首卡上 15、下 25（E-002：卡顶到数字墨迹 22.6，电量条底到卡底 25.3）；largeTitle 行框上沿留白大，上边距因此比 `cardPadding` 小。
        static let headerCardTop: CGFloat = 15
        static let headerCardBottom: CGFloat = 25
        /// 「平均 / 今天」两组之间 40（E-002：平均左缘 36.7，今天左缘 117）；标签到数值 2（墨迹 9.3）。
        static let comparisonColumnGap: CGFloat = 40
        static let comparisonLabelGap: CGFloat = 2
        static let comparisonUnitGap: CGFloat = 1
        /// 两列时长格：两列等宽，标签到数值 2（墨迹 8.3）。
        static let durationLabelGap: CGFloat = 2
        static let durationColumnGap: CGFloat = 16
    }

    /// 图表卡（E-002、E-003、E-113、E-221）：标题行一句结论，下面一道铺满卡内文字宽的细线，再下面是图。
    enum InsightCard {
        /// 卡顶到结论句行框顶 16（墨迹距卡顶约 19）。
        static let topPadding: CGFloat = 16
        /// 结论句行框底到细线 14；细线到下面的内容 13（E-217：细线到「Average」墨迹 16.0）。
        static let sentenceToDivider: CGFloat = 14
        static let dividerToContent: CGFloat = 13
        static let bottomPadding: CGFloat = 20
    }

    /// 每日用量柱图。
    /// 卡底说明段（E-221「关于活动」）：标题、段落、链接之间都是 16（墨迹距 20.7）。
    /// 所在的「活动」卡：卡顶 18、卡底 22，两列时长 → 细线 → 说明段之间 16（墨迹距 19.0 / 19.0）。
    enum Explainer {
        static let paragraphGap: CGFloat = 16
        static let cardTop: CGFloat = 18
        static let cardBottom: CGFloat = 22
        static let blockGap: CGFloat = 16
    }

    enum UsageChart {
        /// 首页概览（E-002、E-217）：柱宽 18、间距 12（相邻柱中心 30pt），柱组靠左，平均线横穿全宽，右端标「平均」。
        static let overviewBarWidth: CGFloat = 18
        static let overviewBarSpacing: CGFloat = 12
        static let overviewPlotHeight: CGFloat = 100
        /// 柱顶两角圆 4，底边平。
        static let barCornerRadius: CGFloat = 4
        /// 全天（浅柱）#E2E2E3，截至某时（深柱）用 `Gradient.pastTop` → `pastBottom`。
        static let allDay = Color(.displayP3, red: 0.886, green: 0.886, blue: 0.890)
        /// 平均线 2pt #CDCDCF。
        static let averageLine = Color(.displayP3, red: 0.804, green: 0.804, blue: 0.812)
        static let averageLineWidth: CGFloat = 2
        /// 详情页（E-003、E-113、E-218、E-221）：刻度在右，三条实线网格；绘图区高 100 对应刻度上限，上方再留 85 给选中标注；高度定在绘图区上，横轴标签另算（E-003 刻度间距 50）。
        static let detailPlotHeight: CGFloat = 100
        static let selectionHeadroom: CGFloat = 85
        static let detailBarWidthRatio: CGFloat = 0.58
        /// 选中标注右缘到竖线 6；竖线 1pt；选中值到日期 2（E-003 墨迹 11.3）。
        static let selectionLineWidth: CGFloat = 1
        static let selectionLabelGap: CGFloat = 6
        static let selectionValueToDate: CGFloat = 2
        /// 图例色点 8，点到文字 6，两项之间 12。
        static let legendDot: CGFloat = 8
        static let legendDotGap: CGFloat = 6
        static let legendItemGap: CGFloat = 12
        /// 横轴标签到图例 14（E-217 墨迹 19.4）。
        static let axisToLegend: CGFloat = 14
        static let grid = Color(uiColor: .systemGray5)
    }

    /// 每小时电量柱图（E-003、E-218）：24 根柱，刻度 0 / 50% / 100% 在右；充电时段铺浅绿底带，顶上一道绿条与闪电。
    enum BatteryLevelChart {
        static let plotHeight: CGFloat = 100
        /// 柱占每小时宽度的 80%，柱顶圆 1.5。
        static let barWidthRatio: Double = 0.8
        static let barCornerRadius: CGFloat = 1.5
        /// 普通柱 #D2D2D4。
        static let normal = Color(.displayP3, red: 0.824, green: 0.824, blue: 0.831)
        /// 充电柱：上 #6ECC75 → 下 #7CD88A。
        static let chargingTop = Color(.displayP3, red: 0.431, green: 0.800, blue: 0.459)
        static let chargingBottom = Color(.displayP3, red: 0.486, green: 0.847, blue: 0.541)
        /// 充电底带 #D3F0D7，即充电绿约 25% 压在白底上。
        static let band = Color(.displayP3, red: 0.827, green: 0.941, blue: 0.843)
        /// 底带顶条比 100% 刻度高 3，粗 3。
        static let bandCapOffset: Double = 6
        static let bandCapThickness: Double = 3
    }

    /// 用量列表（E-002、E-219、E-220）。
    enum UsageList {
        /// App 图标 28，圆角按 App 图标比例；图标到文字 32/3（E-002：图标右缘 64.3，标题左缘 75）。
        static let iconSize: CGFloat = 28
        static let iconToText: CGFloat = 32 / 3
        /// 行上下：独立成卡的列表 15（E-219：两行说明的行距 92），接在首页图表卡里的紧凑列表 8（E-002：一行说明的行距 58）。
        static let rowVerticalPadding: CGFloat = 15
        static let compactRowVerticalPadding: CGFloat = 8
        /// 标题到副标题 2，两行副标题之间 0（E-002 墨迹 8.7，E-219 墨迹 7.3 / 6.7）。
        static let titleToSubtitle: CGFloat = 2
        /// 卡顶小标题上 17.5（E-219 卡顶到墨迹 19.5）；下到整宽细线 16.5（E-219 墨迹到细线 17.7），
        /// 半粗小标题接在图表卡里时 8（E-002 墨迹到细线 9.3）。
        static let captionTop: CGFloat = 17.5
        static let captionBottom: CGFloat = 16.5
        static let captionBottomEmphasized: CGFloat = 8
        /// 嵌进图表卡（IS44）时小标题上方在宿主底距之外再加 3.5（电池首页截图：图例墨迹底到小标题墨迹 27.8，不加时 24.4）。
        static let embeddedCaptionTop: CGFloat = 3.5
        /// 卡底文字行上下各 17（E-002：上一行墨迹到它 51.3，它到卡底 19）。
        static let footerVerticalPadding: CGFloat = 17
        /// 警示图标到百分比 6；百分比到箭头 8.5（墨迹 E-002 11.9、E-219 14.0）。
        static let warningToValue: CGFloat = 6
        static let valueToChevron: CGFloat = 8.5
    }

    enum UsageBarList {
        static let iconSize: CGFloat = 28
        static let iconToText: CGFloat = 15
        /// 行上下 6，标题与用量条行之间再隔 3.7，整行 52（截图细线间距 52.0；不加间隔时实测 48.3）。
        static let rowVerticalPadding: CGFloat = 6
        static let titleToUsage: CGFloat = 3.7
        /// 条高 5、全圆角；短到 10 不再缩（「1分钟」「46秒」「16秒」三行同为 10.0）；条尾到时长 6（墨迹 6.7）。
        static let barHeight: CGFloat = 5
        static let minBarWidth: CGFloat = 10
        static let barToValue: CGFloat = 6
        /// 条色读数 #D1D1D5，即浅色 systemGray4，深色跟着系统走。
        static let bar = Color(uiColor: .systemGray4)
        /// 最长一条右边留出的余量：截图里「1小时6分钟」墨迹右缘 351、箭头墨迹左缘 372.3，
        /// 扣掉文字列到箭头的 8.5 与箭头字形左侧留白，余 7（叠图核对：条 83→275.7、时长 282.7–351）。
        /// 单样本推断，拿到第二张截图再核对。
        static let longestBarReserve: CGFloat = 7.3
        static let textToChevron: CGFloat = 8.5
        /// 卡底「更多内容」上下 16（截图：细线到墨迹 19、墨迹到卡底 19）。
        static let footerVerticalPadding: CGFloat = 16
        /// 卡外分区头墨迹底到卡顶 8.7（样张用，分区头还没立组件）。
        static let headerToCard: CGFloat = 5
    }

    /// 刻度滑杆（E-004，仅样张）：轨道 6pt #E5E5E5 通满行宽，五个刻度点 3pt #C6C6C8 在轨道下 4pt，标签在刻度下 11。
    /// 行内边距：上 12、下 15、左右 24.5（E-004 轨道距卡左缘 24.7，卡顶到轨道 21，标签墨迹到卡底 18）。
    enum TickSlider {
        static let trackHeight: CGFloat = 6
        static let track = Color(.displayP3, red: 0.898, green: 0.898, blue: 0.898)
        static let tickDiameter: CGFloat = 3
        static let tick = Color(.displayP3, red: 0.776, green: 0.776, blue: 0.784)
        static let trackToTick: CGFloat = 4
        static let tickToLabel: CGFloat = 11
        static let rowInsets = EdgeInsets(top: 12, leading: 24.5, bottom: 15, trailing: 24.5)
        /// 滑块是横向胶囊 38 × 24，白底加轻投影。
        static let thumbWidth: CGFloat = 38
        static let thumbHeight: CGFloat = 24
    }

    /// iCloud 储存空间分段条（E-073、E-222、E-223）：上方「储存空间 / 已使用 1.2 TB (共 2 TB)」一行，下面一根 10pt 的条，再下面一组可换行的图例。
    /// 条直接压在页面底上，未用部分是白色轨道；各段之间隔 1pt 白缝。
    enum StorageBar {
        static let height: CGFloat = 10
        static let segmentGap: CGFloat = 1
        /// 一段再小也至少画 6pt 宽（E-073「其他 0.3%」）。
        static let minimumSegmentWidth: CGFloat = 6
        /// 标题行墨迹底到条顶 8，扣行框下沿约 4；条底到图例墨迹 9.7，扣行框上沿约 3。
        static let headerToBar: CGFloat = 4
        static let barToLegend: CGFloat = 6.5
        /// 图例：色点 10，点到文字 4，两项之间 10，两行之间 8（行距 21.3）。
        static let legendDot: CGFloat = 10
        static let legendDotGap: CGFloat = 4
        static let legendItemGap: CGFloat = 10
        static let legendLineGap: CGFloat = 8
    }

    /// 「iPhone 储存空间」顶卡（E-044、2026-11-22 截图）：白卡里「iPhone / 已使用 80.9 GB/256 GB」一行，
    /// 下面一根 21pt 高、圆角 2.5 的分段条，未用部分是近白轨道、剩余容量居中写在轨道里；再下面一行图例。
    enum DeviceStorage {
        static let barHeight: CGFloat = 21
        /// 条两端逐行量角缘，continuous 2.5 与参考逐行一致（误差 0 px）。
        static let barRadius: CGFloat = 2.5
        static let segmentGap: CGFloat = 1
        /// 邮件这类小段只画 1pt（E-044：照片 2.3、邮件 1）。
        static let minimumSegmentWidth: CGFloat = 1
        /// 轨道 #FCFCFC，比白卡暗约 1%。
        static let track = Color.primary.opacity(0.012)
        /// 条的上缘与左缘有一道约 2.7pt 的内阴影，最暗处比本色暗约 6%，右缘与下缘没有。
        static let innerShade = Color.black.opacity(0.07)
        static let innerShadeWidth: CGFloat = 2.7
        /// 卡高 101：卡顶到标题墨迹 18.7，标题墨迹顶到条顶 27.3，条底到图例墨迹 9，图例墨迹底到卡底 14；按测试 Air 截图逐项对齐。
        static let topPadding: CGFloat = 15
        static let headerToBar: CGFloat = 10.67
        static let barToLegend: CGFloat = 6.67
        static let bottomPadding: CGFloat = 11.67
        /// 图例：色点 8，点到字墨迹 5，汉字墨迹到下一个点 11.3（各点落点与参考差 ≤ 1.5pt）。
        static let legendDot: CGFloat = 8
        static let legendDotGap: CGFloat = 4
        static let legendItemGap: CGFloat = 7.5
        /// 图例折行未取样（两张截图都是一行），行距沿用 iCloud 分段条的 8。
        static let legendLineGap: CGFloat = 8
    }

    /// 「储存空间」行内用量条（E-072）：标签后跟一根 70 × 10 的胶囊，填充系统绿，轨道浅灰 #D2D2D4。
    enum StorageMeter {
        static let width: CGFloat = 70
        static let height: CGFloat = 10
        static let track = Color(.displayP3, red: 210 / 255, green: 210 / 255, blue: 212 / 255)
        /// 标签墨迹右缘到条 7.7。
        static let labelToBar: CGFloat = 8
    }

    /// 状态点：iCloud 分区头（10pt，E-072）与推荐卡状态行（11pt，E-224），点到文字 8.7。
    enum StatusDot {
        static let size: CGFloat = 10
        static let rowSize: CGFloat = 11
        static let toText: CGFloat = 8
    }

    /// 服务格卡（E-072「已存至 iCloud」「iCloud+ 功能」）：卡顶一行分区头，下面是灰底小块，第一块独占整行，其余两列。
    enum ServiceGrid {
        /// 卡顶到分区头行框 16，分区头到第一块 17（卡顶到第一块 55）；卡底 20.7。
        static let headerTop: CGFloat = 16
        static let headerToTiles: CGFloat = 17
        static let bottomPadding: CGFloat = 20
        /// 块间距横竖都是 16；块高 64.3，按内容 + 上下边距给，下限 64。
        static let tileGap: CGFloat = 16
        static let tileMinHeight: CGFloat = 64
        /// 块内：图标 28 距块左 8、距块顶 13.7，图标到文字 9.7。
        static let tileLeading: CGFloat = 8
        static let tileTop: CGFloat = 12
        static let iconToText: CGFloat = 9.7
        /// 块底色就是分组页面底 #F2F2F7，描 1/3pt 的 #DDDDE1 边。
        static let tileFill = Color(uiColor: .systemGroupedBackground)
        static let tileStroke = Color(.displayP3, red: 221 / 255, green: 221 / 255, blue: 225 / 255)
    }

    /// 操作行说明卡的储存空间推荐版式（`AppleSettingsActionNoteCard`，`.recommendation`，E-044 与 2026-11-22 截图）：
    /// App 图标 29、左缘距卡 17.7，图标到文字 13.7，文字列仍起于卡左 60（同电池页）；说明 callout。
    enum ActionNote {
        static let appIconSize: CGFloat = 29
        static let appIconLeading: CGFloat = 17.67
        static let appIconToText: CGFloat = 13.67
        /// 细线到说明首行墨迹 18、说明末行墨迹到卡底 17。
        static let recommendationNoteTop: CGFloat = 15.33
        static let recommendationNoteBottom: CGFloat = 15.17
    }

    /// 推荐卡（E-222「检查你的照片和视频」、E-224「已完成和移除的项目」）：左边 40pt App 图标，右边粗体标题、可选状态行与灰色说明。
    enum Recommendation {
        static let iconSize: CGFloat = 40
        /// 只有箭头的卡（E-224）：图标距卡左 12.3、标题墨迹距卡顶 19.7；图标到文字 12.7。
        static let leading: CGFloat = 12
        /// 带卡底动作的卡（E-222）：图标距卡左、卡顶都是 16。
        static let actionLeading: CGFloat = 16
        static let top: CGFloat = 16
        static let bottom: CGFloat = 12
        static let iconToText: CGFloat = 12
        /// 行间距按墨迹顶到墨迹顶取样（E-222、E-224，与 2026-11-22「iCloud 照片」截图一致），值是实测反推的行框间距：
        /// 标题 → 说明 25，标题 → 状态行 22，状态行 → 说明 25。说明行之间按系统行距（20）。
        static let titleToDetail: CGFloat = 5
        static let titleToStatus: CGFloat = 2
        static let statusToDetail: CGFloat = 7
        /// 说明墨迹到细线 16.3、细线到动作墨迹 16、动作到卡底 15.6（2026-11-22「获取 iCloud 电子邮件地址」逐像素核对）。
        static let detailToDivider: CGFloat = 14
        static let actionVerticalPadding: CGFloat = 13
        /// 带卡底动作时，标题墨迹比图标顶低 2.3，比只有箭头的卡多 1.3。
        static let actionTextTop: CGFloat = 1.33
        /// 右上叉号（2026-11-22「获取 iCloud 电子邮件地址」）：13.7pt 见方、quaternaryLabel，墨迹距卡顶 16.7、距卡右 15.3。
        static let dismissTop: CGFloat = 15.67
        static let dismissTrailing: CGFloat = 13.33
    }

    /// 居中说明卡（E-177「高级数据保护」）：卡左右距屏幕 16，内容居中，下面一组双列条目，细线后是居中的蓝色动作。
    enum HeroExplainer {
        static let pageMargin: CGFloat = 16
        static let padding: CGFloat = 16
        /// 卡顶到图标墨迹 29。
        static let top: CGFloat = 26
        /// 图标到标题 20、标题到正文 16、正文到链接 14、链接到提示 14、提示到条目 14（墨迹距 24 / 21.7 / 19.6 / 20.6 / 18）。
        static let iconToTitle: CGFloat = 20
        static let titleToBody: CGFloat = 16
        static let blockGap: CGFloat = 14
        /// 条目图标 22，行距 30，图标到文字 8。
        static let gridIconSize: CGFloat = 22
        static let gridRowGap: CGFloat = 8
        static let gridIconToText: CGFloat = 8
        /// 条目到细线 16，动作上下 14。
        static let gridToDivider: CGFloat = 16
        static let actionVerticalPadding: CGFloat = 14
    }

    /// 功能说明头（E-074「iCloud照片」、E-226「iCloud云备份」）：分组表格第一行，60pt App 图标、title2 粗体标题、灰色说明带内联链接。
    enum FeatureHeader {
        static let iconSize: CGFloat = 60
        static let iconToTitle: CGFloat = 10
        static let titleToBody: CGFloat = 2
    }

    /// 介绍页条目列表（E-225「网页版 iCloud」）：28pt App 图标、body 文字，行距 52。
    enum FeatureList {
        static let iconSize: CGFloat = 28
        static let rowGap: CGFloat = 30
    }

    /// 设备行（2026-11-22「Apple 账户」设备列表）：行首产品图的槽位 36×38，比图标块宽一圈，图按比例缩进槽里。
    enum DeviceRow {
        static let imageWidth: CGFloat = 36
        static let imageHeight: CGFloat = 38
    }

    /// 链接方块（`AppleSettingsLinkTile`，2026-11-22「专注模式过滤条件」）：白卡 190 × 110，左上 App 图标、右上箭头，
    /// 标题与副标题压在卡底。图标墨迹 25.5、距卡左 15.5、距卡顶 11.4；标题墨迹左缘 16.9；副标题墨迹底距卡底 14.1。
    enum LinkTile {
        static let iconSize: CGFloat = 25.5
        static let horizontalPadding: CGFloat = 16
        static let topPadding: CGFloat = 11.5
        /// 副标题墨迹底距卡底 14.1，扣 footnote 行框下沿，设备叠图取 12。
        static let bottomPadding: CGFloat = 12
        /// 卡高 110 是一行标题 + 一行副标题时的高度；字号变大时按内容长高。
        static let minHeight: CGFloat = 110
        /// 角缘两点拟合约 12（中置信）；比 `Radius.card` 小一半多，同 `Radius.inset` 一档。
        static let cornerRadius: CGFloat = 12
        /// 标题 15pt、副标题 13pt 灰（按字宽比导航标题量得），两行之间不另加间距。
        static let titleFont = Font.subheadline
        static let subtitleFont = Font.footnote
    }

    /// 设备页头（2026-11-22「设备信息」）：产品图高 73，图底到设备名 18。
    enum DeviceHeader {
        static let imageHeight: CGFloat = 73
        static let imageToName: CGFloat = 18
    }
}
