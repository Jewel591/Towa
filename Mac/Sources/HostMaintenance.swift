import Foundation

/// 驱动文件和 Core Audio 已加载的设备有独立的生命周期。
struct DriverState: Equatable {
    enum Action { case install, remove }
    let present: Bool
    let loaded: Bool
    let inUse: Bool

    var action: Action? { present ? .remove : (loaded ? nil : .install) }
    var needsRestart: Bool { present != loaded }

    func allows(_ request: Action, connected: Bool) -> Bool {
        !connected && !inUse && action == request
    }
}

/// 提权前只构造命令。安装与移除都在执行时检查目标，校验失败时保留原件。
struct DriverMaintenance {
    static let name = "TowaCommunityMicrophone.driver"
    static let directory = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true)
    let source: URL
    let folder: URL

    var destination: URL { folder.appendingPathComponent(Self.name) }

    private func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    var signingTeam: String? = Bundle.main.object(forInfoDictionaryKey: "DriverSigningTeam") as? String

    func command(_ action: DriverState.Action) -> String {
        guard let team = signingTeam, team.utf8.count == 10,
              team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
            return "echo 'A signing team is required for driver maintenance.' >&2; exit 1"
        }
        let preamble = """
        set -eu
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        folder=\(quote(folder.path))
        target=\(quote(destination.path))
        verify() {
            test -d "$1" && test ! -L "$1" || exit 1
            /usr/bin/codesign --verify --strict --deep -R='anchor apple generic and identifier "org.towa.community.Microphone" and certificate leaf[subject.OU] = "\(team)"' "$1"
        }
        test ! -L "$folder" && test ! -L "$target" || exit 1
        """
        switch action {
        case .install:
            return preamble + "\n" + """
            source=\(quote(source.path))
            test ! -e "$target"
            verify "$source"
            /bin/mkdir -p "$folder"
            stage=$(/usr/bin/mktemp -d "$folder/.towa.XXXXXXXX")
            trap '/bin/rm -rf "$stage"' EXIT
            item="$stage/\(Self.name)"
            /usr/bin/ditto --noqtn "$source" "$item"
            /usr/sbin/chown -Rh root:wheel "$item"
            /bin/chmod -RN "$item"
            /bin/chmod -R go-w "$item"
            verify "$item"
            test ! -e "$target" && test ! -L "$target" || exit 1
            /bin/mv "$item" "$target"
            """
        case .remove:
            return preamble + "\n" + """
            verify "$target"
            stage=$(/usr/bin/mktemp -d "$folder/.towa.XXXXXXXX")
            /bin/mv "$target" "$stage/\(Self.name)" || { /bin/rmdir "$stage"; exit 1; }
            /bin/rm -rf "$stage"
            """
        }
    }
}

@MainActor struct AppRemoval {
    let registered: () -> Bool
    let unregister: () throws -> Void
    let register: () throws -> Void
    let trashCurrentCopy: () throws -> Void

    func perform() throws {
        let restoreLogin = registered()
        if restoreLogin { try unregister() }
        do { try trashCurrentCopy() }
        catch {
            if restoreLogin { try register() }
            throw error
        }
    }
}

@MainActor struct HostMaintenance {
    let inspect: () -> DriverState
    let change: (DriverState.Action) throws -> Void
    let removal: AppRemoval
}
