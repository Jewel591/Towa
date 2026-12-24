import Foundation

/// 在独立临时目录里执行相同的签名与移动命令，不提权，不接触系统音频服务。
@main struct DriverMaintenanceTest {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Towa's test " + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent(DriverMaintenance.name)
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: source)
        let folder = root.appendingPathComponent("HAL")
        let driver = DriverMaintenance(source: source, folder: folder, signingTeam: CommandLine.arguments[2])
        let target = driver.destination
        func check(_ action: DriverState.Action, success: Bool) throws {
            let command = driver.command(action).replacingOccurrences(of: "root:wheel", with: "\(getuid()):\(getgid())")
            precondition(!command.contains("/Library/Audio/") && !command.contains("killall"))
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            try process.run()
            process.waitUntilExit()
            precondition((process.terminationStatus == 0) == success, "Unexpected result for \(action)")
        }
        try check(.install, success: true)
        try check(.install, success: false)
        let other = folder.appendingPathComponent("Other.driver")
        try Data([1]).write(to: other)
        try check(.remove, success: true)
        precondition(!files.fileExists(atPath: target.path))
        try files.createSymbolicLink(at: target, withDestinationURL: source)
        try check(.remove, success: false)
        try check(.install, success: false)
        precondition(files.fileExists(atPath: source.path))
        try files.removeItem(at: target)
        try files.createDirectory(at: target, withIntermediateDirectories: false)
        try check(.remove, success: false)
        try check(.install, success: false)
        precondition(files.fileExists(atPath: target.path))
        try files.removeItem(at: target)
        try Data([42]).write(to: source.appendingPathComponent("Contents/MacOS/TowaCommunityMicrophone"))
        try check(.install, success: false)
        let untouched = try Data(contentsOf: other)
        precondition(untouched == Data([1]) && !files.fileExists(atPath: target.path))
        print("Driver maintenance checks passed")
    }
}
