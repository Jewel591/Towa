import Foundation

/// 领域处理器在回调和后台任务里复核会话时读取的协调者状态，由 HostService 提供。
/// 处理器只读取这些判断，不各自保存连接、暂停、显示器代次或控制权。
@MainActor protocol HostSessionState: AnyObject {
    /// 当前连接。连接结束或被同一手机的新连接替换后不再相同。
    var link: HostLink? { get }
    /// 当前采集流。切换显示器会重建。
    var capture: (any HostCapture)? { get }
    var workspace: Workspace? { get }
    var canControl: Bool { get }
    /// 正在切换显示器。旧画面上的输入与语音都不放行。
    var displaySwitching: Bool { get }
}

/// 接收循环为一条控制消息得出的判断。暂停、显示器代次与控制权都在循环里统一核对，
/// 处理器按这里的结论执行，不重新推导。
@MainActor struct ViewerTurn {
    let peer: HostLink
    let screen: any HostCapture
    let workspace: Workspace
    let event: DesktopInput
    /// 手机按显示器代次通信。旧版手机不带代次，改按是否正在切换显示器判断。
    let identified: Bool
    /// 消息属于当前显示器代次。旧版手机恒为 true。
    let currentGeneration: Bool
    /// 有控制权，且消息属于当前显示器。
    let interactive: Bool
    /// 逐批复核：连接未变、未暂停、仍有控制权、仍属当前显示器。投递长文期间这些状态可能变化。
    let stillInteractive: () -> Bool
}
