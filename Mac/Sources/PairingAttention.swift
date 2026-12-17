/// 首次配对的六位码只在 Towa 自己的窗口里显示。其他应用全屏时系统可能不把 Towa 切到前台，
/// 这时用系统的「请求注意」让程序坞图标跳动，由用户自己点回来。每个配对请求只请求一次，
/// 状态刷新不会重复触发；请求结束或被新请求取代时取消，恢复原状。
struct PairingAttention {
    private var current: (id: String, request: Int)?

    var active: Bool { current != nil }

    mutating func update(pairing id: String?, request: () -> Int, cancel: (Int) -> Void) {
        guard id != current?.id else { return }
        if let current { cancel(current.request) }
        current = id.map { ($0, request()) }
    }
}
