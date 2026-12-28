import Foundation
import Testing

@MainActor @Suite struct HostAvailabilityTests {
    private func check(_ run: (HostAvailability, UserDefaults) -> Void) {
        let suite = "TowaAvailabilityTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        run(HostAvailability(preferences: prefs), prefs)
    }

    // #14 C14 仅桌面会话持有保活，重复进入同一状态或退出都不能重复计数。
    @Test func sleepAssertionLivesOnlyWhileStreaming() {
        var starts = 0, stops = 0
        var activity: HostActivity? = HostActivity {
            starts += 1
            return { stops += 1 }
        }
        let idle: [HostService.State] = [.starting, .waiting(.network), .ready, .connecting,
                                         .pairing(.init(id: "test", code: "000000")), .failed(.network), .stopped]
        for state in idle { activity?.update(state) }
        #expect(starts == 0 && stops == 0)
        for state in idle {
            activity?.update(.streaming)
            activity?.update(.streaming)
            #expect(activity?.held == true && starts == stops + 1)
            activity?.update(state)
            activity?.update(.stopped)
            #expect(activity?.held == false && starts == stops)
        }
        activity?.update(.streaming)
        activity = nil
        #expect(starts == idle.count + 1 && stops == starts)
    }

    @Test func defaultLaunchAndFirstAuthorizationNeedNoSecondClick() {
        check { policy, prefs in
            #expect(policy.automatic && policy.resumeAfterSleep)
            #expect(!policy.launch(authorized: false))
            #expect(!policy.permissionChanged(authorized: false))
            #expect(policy.permissionChanged(authorized: true))
            #expect(!policy.permissionChanged(authorized: true))
            #expect(HostAvailability(preferences: prefs).launch(authorized: true))
        }
    }

    // #60 首页不再先问用途。新装的 Mac 等用户自己打开开关，打开后缺权限也记得住；老用户的设置不变。
    @Test func aNewMacSharesOnlyAfterItIsTurnedOn() {
        check { policy, prefs in
            policy.firstLaunch(usedBefore: false)
            #expect(!policy.launch(authorized: true) && !policy.waitingForPermission)
            #expect(!policy.start(authorized: false) && policy.waitingForPermission)
            // 授权后系统会要求重新打开应用。
            let next = HostAvailability(preferences: prefs)
            next.firstLaunch(usedBefore: false)
            #expect(next.launch(authorized: true))
            // 等待权限时关掉开关，之后授权也不开始。
            #expect(!next.start(authorized: false))
            next.pause()
            #expect(!next.waitingForPermission && !next.permissionChanged(authorized: true))
        }
        check { policy, _ in
            policy.firstLaunch(usedBefore: true)
            #expect(policy.launch(authorized: true))
        }
    }

    // #14 A06 恢复授权只恢复之前的共享，手动暂停仍然优先。
    @Test func restoredCaptureRespectsSharingIntent() {
        check { policy, _ in
            policy.automatic = false
            #expect(policy.start(authorized: true))
            policy.captureRevoked()
            #expect(!policy.permissionChanged(authorized: false))
            #expect(policy.permissionChanged(authorized: true))
            #expect(!policy.permissionChanged(authorized: true))
            #expect(!policy.automatic)
            policy.captureRevoked()
            policy.pause()
            #expect(!policy.permissionChanged(authorized: true))
        }
    }

    @Test func manualStopSurvivesActivationSleepAndRelaunch() {
        check { policy, prefs in
            #expect(policy.launch(authorized: true))
            policy.pause()
            #expect(!policy.permissionChanged(authorized: true))
            policy.suspend(sleep: true, sharing: false)
            #expect(!policy.resume(sleep: true, authorized: true))
            let next = HostAvailability(preferences: prefs)
            #expect(!next.launch(authorized: true))
            #expect(next.start(authorized: true))
            #expect(HostAvailability(preferences: prefs).launch(authorized: true))
        }
    }

    @Test func preservedOptOutOnlyAllowsExplicitStart() {
        check { policy, prefs in
            prefs.set(false, forKey: "autoShare")
            prefs.set(false, forKey: "resumeSharing")
            #expect(!policy.launch(authorized: true))
            #expect(!policy.start(authorized: false))
            #expect(policy.permissionChanged(authorized: true))
            policy.suspend(sleep: true, sharing: true)
            #expect(!policy.resume(sleep: true, authorized: true))
            #expect(!policy.permissionChanged(authorized: true))
            #expect(!HostAvailability(preferences: prefs).launch(authorized: true))
        }
    }

    @Test func nestedSleepAndUserSwitchRestoreOnlyOnce() {
        check { policy, _ in
            policy.suspend(sleep: true, sharing: true)
            policy.suspend(sleep: false, sharing: false)
            #expect(!policy.resume(sleep: true, authorized: true))
            #expect(!policy.permissionChanged(authorized: true))
            #expect(policy.resume(sleep: false, authorized: true))
            #expect(!policy.resume(sleep: false, authorized: true))
        }
    }

    @Test func cancellingPendingAuthorizationPreventsImplicitStart() {
        check { policy, _ in
            #expect(!policy.launch(authorized: false))
            policy.automatic = false
            #expect(!policy.permissionChanged(authorized: true))
            policy.pause()
            policy.automatic = true
            #expect(policy.launch(authorized: true))
        }
    }

    @Test func duplicateCopyCannotOwnTheListenerUntilOriginalExits() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func whileRunning() throws {
            let claim = try HostInstance.acquire(in: directory)
            let owner = try #require(claim)
            try withExtendedLifetime(owner) {
                let duplicate = try HostInstance.acquire(in: directory)
                #expect(duplicate == nil)
                let otherUser = directory.appendingPathComponent("another-home")
                let separate = try HostInstance.acquire(in: otherUser)
                #expect(separate != nil)
            }
        }
        try whileRunning()
        try whileRunning()
    }
}
