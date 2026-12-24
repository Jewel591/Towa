import Foundation
import Testing

@Suite struct CommunityDriverTests {
    // #29 未签名构建不能生成可写入系统驱动目录的指令。
    @Test func requiresSigningTeam() {
        let root = URL(fileURLWithPath: "/tmp/example")
        for team: String? in [nil, "", "bad", "ABC123456;"] {
            let driver = DriverMaintenance(source: root, folder: root, signingTeam: team)
            for action: DriverState.Action in [.install, .remove] {
                let command = driver.command(action)
                #expect(command.hasSuffix("exit 1"))
                #expect(!command.contains(root.path))
            }
        }
    }

    @Test func bindsBothActionsToCommunityDriver() {
        let root = URL(fileURLWithPath: "/tmp/example")
        let driver = DriverMaintenance(source: root, folder: root, signingTeam: "ABCDEFGHIJ")
        #expect(driver.destination.lastPathComponent == "TowaCommunityMicrophone.driver")
        for action: DriverState.Action in [.install, .remove] {
            let command = driver.command(action)
            #expect(command.contains("anchor apple generic"))
            #expect(command.contains("org.towa.community.Microphone"))
            #expect(command.contains("certificate leaf[subject.OU] = \"ABCDEFGHIJ\""))
        }
    }
}
