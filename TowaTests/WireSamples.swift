import Foundation

/// 两端共用的协议固定样本（#34 阶段 0），同时编入 iOS 与 Mac 测试。
///
/// 键集合、类型与取值都是跨版本约束：App Store 上的旧版手机与已安装的旧版 Mac 只认这些形状。
/// 改动任何一条前，先确认新旧两端都能处理，不要为了让测试通过而改样本。
/// - `legacy.` 开头的是旧版本仍会发出的形状，只验证接收端的处理，不由当前代码产出。
/// - 取值 `"*int"`、`"*string"` 表示该键必须存在且类型一致，取值随运行环境变化。
/// - 手机经 `InputChannel` 排队的消息带当前显示器代次，样本统一为 3。
nonisolated enum WireSamples {
    /// 手机发往 Mac 的 0x10 控制记录。
    static let viewer: [String: String] = [
        // 经 InputChannel 排队，带显示器代次。
        "key.down": #"{"t":"key","code":4,"down":true,"mods":0,"generation":3}"#,
        "key.up": #"{"t":"key","code":4,"down":false,"mods":0,"generation":3}"#,
        "key.returnAfterText": #"{"t":"key","code":40,"down":true,"mods":0,"afterText":1,"generation":3}"#,
        "key.returnRelease": #"{"t":"key","code":40,"down":false,"mods":0,"generation":3}"#,
        "pointer.down": #"{"t":"pointer","kind":"down","x":0.25,"y":0.5,"button":0,"t0":1,"generation":3}"#,
        "scroll": #"{"t":"scroll","x":0.25,"y":0.5,"dx":0,"dy":-12,"generation":3}"#,
        "magnify": #"{"t":"magnify","kind":"change","x":0.25,"y":0.5,"dx":0.5,"generation":3}"#,
        "rotate": #"{"t":"rotate","kind":"begin","x":0.25,"y":0.5,"dx":-15,"generation":3}"#,
        "cursorSync": #"{"t":"cursorSync","down":true,"t0":1,"generation":3}"#,
        "windows.bring": #"{"t":"windows","kind":"bring","generation":3}"#,
        "viewerActive.pause": #"{"t":"viewerActive","down":false,"t0":7,"generation":3}"#,
        "viewerActive.resume": #"{"t":"viewerActive","down":true,"t0":7,"generation":3}"#,
        "macShortcut.window": #"{"t":"macShortcut","kind":"closeWindow","msg":"com.apple.Terminal","generation":3}"#,
        "macShortcut.system": #"{"t":"macShortcut","kind":"spotlight","generation":3}"#,
        "appShortcut.key": #"{"t":"appShortcut","code":25,"mods":8,"msg":"com.apple.Terminal","generation":3}"#,
        "appShortcut.symbol": #"{"t":"appShortcut","kind":"/","msg":"com.apple.Terminal","generation":3}"#,
        "pictureReady": #"{"t":"pictureReady","picture":{"reason":"initial","received":10,"enqueued":12,"renderer":15,"ready":20},"generation":3}"#,
        "text": #"{"t":"text","msg":"hello","t0":1,"generation":3}"#,
        "text.submit": #"{"t":"text","msg":"hello","t0":1,"submit":true,"generation":3}"#,
        "selection": #"{"t":"selection","t0":4,"generation":3}"#,
        "caret.begin": #"{"t":"caret","kind":"begin","msg":"com.apple.Terminal","t0":9,"generation":3}"#,
        "caret.move": #"{"t":"caret","kind":"word","code":-2,"down":true,"t0":9,"generation":3}"#,
        "caret.end": #"{"t":"caret","kind":"end","t0":9,"generation":3}"#,
        "navigation.press": #"{"t":"navigation","kind":"press","msg":"{\"token\":\"6F1C5D0A-2B1E-4C59-9E0B-1B7F0C3A9D21\",\"id\":\"home\"}","t0":1,"generation":3}"#,
        "sound.on": #"{"t":"sound","kind":"opus","down":true,"t0":5,"generation":3}"#,
        "sound.off": #"{"t":"sound","down":false,"t0":5,"generation":3}"#,
        "canvas": #"{"t":"canvas","w":1600,"h":1000,"scale":2,"hz":60,"generation":3}"#,
        "fitWindow.follow": #"{"t":"fitWindow","kind":"follow","down":true,"w":1600,"h":1000,"windowScale":"largerText","generation":3}"#,
        "fitWindow.selected": #"{"t":"fitWindow","down":true,"w":1600,"h":1000,"generation":3}"#,
        "fitWindow.off": #"{"t":"fitWindow","down":false,"generation":3}"#,
        "dictate": #"{"t":"dictate","t0":8,"generation":3}"#,
        "screens.only": #"{"t":"screens","kind":"only","generation":3}"#,
        "screens.beside": #"{"t":"screens","kind":"beside","generation":3}"#,
        "selectDisplay": #"{"t":"selectDisplay","code":2,"generation":3}"#,
        "restoreWindows": #"{"t":"restoreWindows","generation":3}"#,
        "apps.list": #"{"t":"apps","kind":"list","generation":3}"#,
        "apps.list.cached": #"{"t":"apps","kind":"list","msg":"cached","generation":3}"#,
        "apps.activate": #"{"t":"apps","kind":"activate","msg":"com.apple.Terminal","t0":2,"generation":3}"#,
        "apps.installed": #"{"t":"apps","kind":"installed","t0":2,"generation":3}"#,
        "apps.dismiss": #"{"t":"apps","kind":"dismiss","generation":3}"#,
        "apps.icon": #"{"t":"apps","kind":"icon","msg":"com.apple.Terminal","t0":2,"generation":3}"#,
        "apps.launch": #"{"t":"apps","kind":"launch","code":3,"msg":"com.apple.Terminal","t0":2,"generation":3}"#,
        "media.launchpad": #"{"t":"media","kind":"launchpad","generation":3}"#,
        "appWindows.list": #"{"t":"appWindows","kind":"list","msg":"com.apple.Terminal","t0":2,"generation":3}"#,
        "appWindows.watch": #"{"t":"appWindows","kind":"watch","msg":"com.apple.Terminal","t0":2,"windowIDs":[11,12],"generation":3}"#,
        "appWindows.moveHere": #"{"t":"appWindows","kind":"moveHere","code":11,"msg":"com.apple.Terminal","t0":2,"windowIDs":[11,12],"generation":3}"#,
        "appWindows.raise": #"{"t":"appWindows","kind":"raise","code":11,"msg":"com.apple.Terminal","t0":2,"generation":3}"#,
        "appWindows.done": #"{"t":"appWindows","kind":"done","generation":3}"#,
        // 代次由画面进度自带，不经排队改写。
        "pictureProgress": #"{"t":"pictureProgress","generation":4,"picture":{"reason":"display","received":10,"enqueued":12}}"#,
        // 不经 InputChannel 的直接发送路径，不带代次。
        "hello": #"{"t":"hello","kind":"physicalDisplays","msg":"iPhone18,2","w":1600,"h":1000,"scale":2,"hz":60,"fps":30,"kbps":12000,"v":1,"textPriority":true,"usageSubtitle":true,"layoutID":"L1","windowCrop":true}"#,
        "bye.user": #"{"t":"bye","kind":"user"}"#,
        "bye.background": #"{"t":"bye","kind":"background"}"#,
        "bye.disappeared": #"{"t":"bye","kind":"disappeared"}"#,
        "bye.videoSettings": #"{"t":"bye","kind":"videoSettings"}"#,
        "bye.reconnecting": #"{"t":"bye","kind":"reconnecting"}"#,
        "mic.forward": #"{"t":"mic","down":true,"t0":8}"#,
        "mic.dictate": #"{"t":"mic","kind":"dictate","down":true,"t0":8}"#,
        "mic.weType": #"{"t":"mic","kind":"weType","down":true,"t0":8}"#,
        "mic.off": #"{"t":"mic","down":false,"t0":8}"#,
        "ping": #"{"t":"ping","t0":"*int"}"#,
        "data.low": #"{"t":"data","kind":"low","kbps":0,"msg":"constrained"}"#,
        "data.full": #"{"t":"data","kind":"full","kbps":0}"#,
        "keyframe": #"{"t":"keyframe"}"#,
        // 旧版手机。
        "legacy.hello": #"{"t":"hello","w":1600,"h":1000,"fps":30,"kbps":12000}"#,
        "legacy.sound": #"{"t":"sound","down":true,"t0":5}"#,
        "legacy.data": #"{"t":"data","kind":"low"}"#,
        "legacy.apps.activate": #"{"t":"apps","kind":"activate","msg":"com.apple.Terminal"}"#,
        "legacy.key": #"{"t":"key","code":4,"down":true,"mods":0}"#,
        "legacy.unknown": #"{"t":"futureMessage","kind":"x"}"#,
    ]

    /// Mac 发往手机的 0x10 控制记录。
    static let host: [String: String] = [
        "viewerResumed": #"{"t":"viewerResumed","t0":7}"#,
        "mic.on": #"{"t":"mic","t0":8,"kind":"on"}"#,
        "mic.waiting": #"{"t":"mic","t0":8,"kind":"waiting"}"#,
        "mic.off": #"{"t":"mic","t0":8,"kind":"off"}"#,
        "mic.failed": #"{"t":"mic","t0":8,"kind":"failed"}"#,
        "dictation": #"{"t":"dictation","kind":"started","t0":8}"#,
        "codexUsage": #"{"t":"codexUsage","msg":"{\"usedPercent\":40,\"windowDurationMins\":300,\"resetsAt\":1900000000}"}"#,
        "codexUsage.cleared": #"{"t":"codexUsage"}"#,
        "capabilities": #"{"t":"capabilities","msg":"control,textReceipt,navigation,navigationReceipt,apps,appShortcuts,symbolKeys,macShortcuts,activationReceipt,windows,windowReceiptIDs,livePreviews,fitWindow,followWindow,windowScale,selection,caret,textSubmit,viewerPause,sound"}"#,
        "capabilities.viewOnly": #"{"t":"capabilities","msg":"viewOnly,viewerPause"}"#,
        "displayList": #"{"t":"displayList","msg":"{\"items\":[{\"id\":1,\"name\":\"Built-in Display\",\"bounds\":[[0,0],[1512,982]],\"scale\":2,\"main\":true}],\"selected\":1,\"generation\":1}"}"#,
        "displayChanged": #"{"t":"displayChanged","msg":"{\"items\":[{\"id\":1,\"name\":\"Built-in Display\",\"bounds\":[[0,0],[1512,982]],\"scale\":2,\"main\":true}],\"selected\":1,\"generation\":2}"}"#,
        "screens.mirrored": #"{"t":"screens","kind":"beside","mirrored":true}"#,
        "windowRegion.active": #"{"t":"windowRegion","kind":"active","x":0.25,"y":0,"w":0.5,"h":1}"#,
        "windowRegion.off": #"{"t":"windowRegion","kind":"off"}"#,
        "windowRegion.resumeSelected": #"{"t":"windowRegion","kind":"resumeSelected"}"#,
        "sound.on": #"{"t":"sound","kind":"on","t0":5}"#,
        "sound.failed": #"{"t":"sound","kind":"failed","t0":5}"#,
        "caret.ready": #"{"t":"caret","kind":"ready","t0":9}"#,
        "textFocus.on": #"{"t":"textFocus","kind":"on","x":0.25,"y":0.5,"w":0.5,"h":0.125}"#,
        "textFocus.off": #"{"t":"textFocus","kind":"off"}"#,
        "selection.text": #"{"t":"selection","t0":4,"kind":"text","msg":"hello"}"#,
        "selection.unavailable": #"{"t":"selection","t0":4,"kind":"unavailable"}"#,
        "selection.oversized": #"{"t":"selection","t0":4,"kind":"oversized"}"#,
        "textReceipt.posted": #"{"t":"textReceipt","t0":1,"kind":"posted"}"#,
        "textReceipt.rejected": #"{"t":"textReceipt","t0":1,"kind":"rejected"}"#,
        "navigation.list": #"{"t":"navigation","kind":"list","msg":"{\"token\":\"6F1C5D0A-2B1E-4C59-9E0B-1B7F0C3A9D21\",\"items\":[{\"id\":\"home\",\"label\":\"Home\",\"selected\":true}]}"}"#,
        "navigation.sidebar": #"{"t":"navigation","kind":"list","msg":"{\"token\":\"6F1C5D0A-2B1E-4C59-9E0B-1B7F0C3A9D21\",\"items\":[],\"reason\":\"scanLimit\",\"sidebar\":{\"label\":\"Hide sidebar\",\"frame\":[[0.25,0.5],[0.125,0.0625]]}}"}"#,
        "navigation.result": #"{"t":"navigation","kind":"performed","t0":1}"#,
        "navigation.unavailable": #"{"t":"navigation","kind":"unavailable","t0":1}"#,
        "apps.list": #"{"t":"apps","kind":"list","msg":"[{\"bundle\":\"com.apple.Terminal\",\"name\":\"Terminal\",\"front\":true,\"icon\":\"AAAA\"}]"}"#,
        "apps.activated": #"{"t":"apps","kind":"activated","msg":"com.apple.Terminal","t0":2}"#,
        "apps.activateFailed": #"{"t":"apps","kind":"activateFailed","msg":"com.apple.Terminal","t0":2}"#,
        "apps.installed": #"{"t":"apps","kind":"installed","msg":"[{\"bundle\":\"com.apple.Terminal\",\"name\":\"Terminal\",\"alias\":\"终端\"}]","t0":2}"#,
        "apps.icon": #"{"t":"apps","kind":"icon","msg":"com.apple.Terminal","t0":2,"img":"*string"}"#,
        "appWindows.list": #"{"t":"appWindows","kind":"list","msg":"{\"bundle\":\"com.apple.Terminal\",\"request\":2,\"windows\":[{\"id\":11,\"fullScreen\":false,\"movable\":true,\"title\":\"zsh\",\"minimized\":false,\"elsewhere\":true,\"front\":true}]}"}"#,
        "appWindows.picture": #"{"t":"appWindows","kind":"picture","msg":"com.apple.Terminal","code":11,"img":"*string"}"#,
        "appWindows.unavailable": #"{"t":"appWindows","kind":"unavailable","msg":"com.apple.Terminal","code":11}"#,
        "appWindows.moved": #"{"t":"appWindows","kind":"moved","code":11,"msg":"com.apple.Terminal","t0":2}"#,
        "appWindows.moveFailed": #"{"t":"appWindows","kind":"moveFailed","code":11,"msg":"com.apple.Terminal","t0":2}"#,
        "appWindows.raiseFailed": #"{"t":"appWindows","kind":"raiseFailed","code":11,"msg":"com.apple.Terminal","t0":2}"#,
        "videoSettings": #"{"t":"videoSettings","fps":60,"w":1600,"h":1000,"depth":2,"kbps":8000}"#,
        "videoSource": #"{"t":"videoSource","x":0.25,"y":0,"w":0.5,"h":1,"pw":2000,"ph":2000,"dw":2000,"dh":1000}"#,
        "pong": #"{"t":"pong","t0":4,"encodeMS":0,"writeMS":0,"replaced":0,"captureState":"available"}"#,
        "pong.rates": #"{"t":"pong","t0":5,"encodeMS":3,"writeMS":1,"replaced":1,"captureState":"available","captureFPS":2,"encodeFPS":1}"#,
        "cursor.visible": #"{"t":"cursor","t0":1,"visible":true,"x":0.5,"y":0.25}"#,
        "cursor.hidden": #"{"t":"cursor","t0":1,"visible":false}"#,
        "endedAtMac": #"{"t":"endedAtMac"}"#,
        "endedAtMac.sharingStopped": #"{"t":"endedAtMac","kind":"sharingStopped"}"#,
        "endedAtMac.accessRevoked": #"{"t":"endedAtMac","kind":"accessRevoked"}"#,
        "captureDenied": #"{"t":"captureDenied"}"#,
        // 旧版 Mac 或未来版本。
        "legacy.videoSettings": #"{"t":"videoSettings","fps":30,"w":1600,"h":1000}"#,
        "legacy.endedAtMac.future": #"{"t":"endedAtMac","kind":"somethingNew"}"#,
        "legacy.appWindows.moved": #"{"t":"appWindows","kind":"moved","code":11,"msg":"com.apple.Terminal"}"#,
        "legacy.appWindows.list": #"{"t":"appWindows","kind":"list","msg":"{\"bundle\":\"com.apple.Terminal\",\"windows\":[{\"id\":11,\"title\":\"zsh\",\"minimized\":false,\"elsewhere\":false,\"front\":true}]}"}"#,
        "legacy.unknown": #"{"t":"futureMessage","kind":"x"}"#,
    ]

    /// 名称不以 `legacy.` 开头的样本必须由当前代码产出。
    static func produced(_ samples: [String: String]) -> Set<String> {
        Set(samples.keys.filter { !$0.hasPrefix("legacy.") })
    }

    /// 解码用的具体记录：占位取值换成同类型的固定值。
    static func record(_ text: String) -> Data {
        Data(text.replacingOccurrences(of: #""*int""#, with: "1")
            .replacingOccurrences(of: #""*string""#, with: #""AAAA""#).utf8)
    }
}

/// 规整后的 JSON 值，区分布尔、数字、字符串、数组、对象与 null。
/// 字符串里承载的第二层 JSON 按结构比较，键顺序与空白不影响结果。
nonisolated indirect enum WireValue: Equatable, CustomStringConvertible {
    case null, bool(Bool), number(Double), string(String)
    case embedded(WireValue)
    case array([WireValue]), object([String: WireValue])
    /// 只出现在样本里：键必须存在且类型一致。
    case anyInt, anyString

    static func sample(_ text: String) throws -> Self {
        Self(try JSONSerialization.jsonObject(with: Data(text.utf8)), sample: true)
    }

    static func record(_ data: Data) throws -> Self {
        Self(try JSONSerialization.jsonObject(with: data), sample: false)
    }

    private init(_ json: Any, sample: Bool) {
        switch json {
        case let number as NSNumber:
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        case let text as String:
            if sample, text == "*int" { self = .anyInt }
            else if sample, text == "*string" { self = .anyString }
            else if text.first == "{" || text.first == "[",
                    let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                self = .embedded(Self(inner, sample: sample))
            } else { self = .string(text) }
        case let list as [Any]: self = .array(list.map { Self($0, sample: sample) })
        case let map as [String: Any]: self = .object(map.mapValues { Self($0, sample: sample) })
        default: self = .null
        }
    }

    /// 以样本为准比较实际记录。
    func matches(_ actual: Self) -> Bool {
        switch (self, actual) {
        case (.anyInt, .number(let value)): value == value.rounded()
        case (.anyString, .string), (.anyString, .embedded): true
        case (.embedded(let expected), .embedded(let value)): expected.matches(value)
        case (.array(let expected), .array(let values)):
            expected.count == values.count && zip(expected, values).allSatisfy { $0.matches($1) }
        case (.object(let expected), .object(let values)):
            Set(expected.keys) == Set(values.keys) && expected.allSatisfy { key, value in values[key].map(value.matches) == true }
        default: self == actual
        }
    }

    var description: String {
        switch self {
        case .null: "null"
        case .bool(let value): "\(value)"
        case .number(let value): value == value.rounded() && abs(value) < 1e15 ? "\(Int(value))" : "\(value)"
        case .string(let value): "\"\(value)\""
        case .embedded(let value): "json(\(value))"
        case .array(let values): "[" + values.map(\.description).joined(separator: ",") + "]"
        case .object(let values): "{" + values.keys.sorted().map { "\"\($0)\":\(values[$0]!)" }.joined(separator: ",") + "}"
        case .anyInt: "*int"
        case .anyString: "*string"
        }
    }
}
