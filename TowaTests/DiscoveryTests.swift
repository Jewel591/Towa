import SceneKit
import simd
import Testing
@testable import Towa

@Suite struct DiscoveryTests {
    // #3。全新安装没有自用模型。空场景不能取代设备列表、详情与连接面板中的系统图标。
    @MainActor @Test func missingLocalModelKeepsSystemArtwork() async throws {
        let missing = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let asset = try await AppleModelStore.load(.largeBook, directory: missing)
        #expect(asset == nil)
    }

    @Test func advertisedModelTakesPriorityOverComputerName() {
        #expect(MacShape.resolve("MacBook Pro (16-inch, 2021)", host: "Mac mini") == .largeBook)
        #expect(MacShape.resolve("MacBook Pro (14-inch, 2023)", host: "Work") == .book)
        #expect(MacShape.resolve("MacBook Air (M2, 2022)", host: "Home") == .air)
        #expect(MacShape.resolve("Mac mini (2024)", host: "Home") == .mini)
        #expect(MacShape.resolve("Mac Studio", host: "Home") == .studio)
        #expect(MacShape.resolve("Mac Pro", host: "Home") == .tower)
        #expect(MacShape.resolve("iMac (24-inch, 2021)", host: "Home") == .imac)
        #expect(MacShape.resolve("", host: "Office MacBook Air") == .air)
        #expect(MacShape.resolve("", host: "Office") == .unknown)
    }

    @Test func officialModelsMatchDisplaySizeAndNeverInventAnUnknownDevice() {
        #expect(MacShape.resolve("MacBook Air (15-inch, M3, 2024)", host: "Work") == .largeAir)
        #expect(MacShape.largeAir.filename?.contains("15in") == true)
        #expect(MacShape.largeBook.filename?.contains("_16_") == true)
        #expect(MacShape.tower.filename == nil)
        #expect(MacShape.unknown.filename == nil)
    }

    // #14：Mac 广播完整产品名。界面只显示机型家族，括号里未本地化的尺寸和年份不显示。
    @Test func cardsShowTheModelFamilyWithoutSizeAndYear() {
        #expect(MacShape.family("MacBook Pro (16-inch, 2021)") == "MacBook Pro")
        #expect(MacShape.family("MacBook Air (15-inch, M3, 2024)") == "MacBook Air")
        #expect(MacShape.family("Mac mini (2024)") == "Mac mini")
        #expect(MacShape.family("iMac（24 英寸，2021）") == "iMac")
        #expect(MacShape.family("Mac Studio") == "Mac Studio")
        #expect(MacShape.family("  Mac  ") == "Mac")
        #expect(MacShape.family("") == "")
    }

    // #14：选图必须用完整产品名。防止的回归：把显示用的家族名传给选图，16 英寸和 15 英寸机型又被画成小尺寸。
    @Test func artworkNeedsTheFullModelBecauseTheFamilyDropsTheSize() {
        let pro = "MacBook Pro (16-inch, 2021)", air = "MacBook Air (15-inch, M3, 2024)"
        #expect(MacShape.resolve(pro, host: "Work") == .largeBook)
        #expect(MacShape.resolve(MacShape.family(pro), host: "Work") == .book)
        #expect(MacShape.resolve(air, host: "Work") == .largeAir)
        #expect(MacShape.resolve(MacShape.family(air), host: "Work") == .air)
    }

    // #14：主机回退时只广播家族名或 Mac，仍要选到对应外形；认不出的型号退回按电脑名判断。
    @Test func familyOnlyAndUnrecognisedModelsStillPickAShape() {
        #expect(MacShape.resolve("MacBook Pro", host: "Work") == .book)
        #expect(MacShape.resolve("Mac mini", host: "Work") == .mini)
        #expect(MacShape.resolve("Mac", host: "Work") == .unknown)
        #expect(MacShape.resolve("Mac", host: "Studio iMac") == .imac)
        #expect(MacShape.resolve("Apple Virtual Machine 1", host: "Work") == .unknown)
    }

    // #12：列表图槽里的产品图要撑满槽位。沿用展示页的留白时模型只占槽宽四成左右，这条断言会变红。
    @Test func slotFramingFillsTheSlotWidthUnlikeTheShowcaseMargin() {
        // 笔记本形状的外框（最长边 3.55），相机在正前上方俯视，槽位 36×38。
        let half = SIMD3<Float>(1.775, 0.12, 1.2)
        let tilt = Float(atan2(2.8, 10))
        let right = SIMD3<Float>(1, 0, 0), up = SIMD3<Float>(0, cos(tilt), -sin(tilt))
        let aspect: Float = 36 / 38
        let width = Double(half.x * cos(MacFraming.rest) + half.z * abs(sin(MacFraming.rest)))
        let slot = MacFraming.slot(half: half, right: right, up: up, aspect: aspect)
        let filled = width / (slot * Double(aspect))
        #expect(filled > 0.95 && filled <= 1)
        #expect(width / (MacFraming.showcase * Double(aspect)) < 0.6)
    }

    // #12：图槽实际走的布景必须把相机收紧到模型外框，展示页的布景保留留白。
    // 防止的回归：渲染路径漏掉收紧相机，取景公式的断言照样通过而设备行里的 Mac 又缩成一小块。
    @MainActor @Test func slotStageTightensTheCameraOntoTheModel() throws {
        let aspect: Float = 36 / 38
        func laptop() -> SCNNode { SCNNode(geometry: SCNBox(width: 3.55, height: 0.24, length: 2.4, chamferRadius: 0)) }
        let (scene, camera) = ProductScene.stage(shape: .book, asset: laptop(), slot: aspect)
        let body = try #require(scene.rootNode.childNode(withName: "body", recursively: false))
        let bounds = body.boundingBox
        let half = (SIMD3<Float>(bounds.max) - SIMD3<Float>(bounds.min)) / 2 * body.simdScale
        let right = camera.simdWorldRight
        let turned = simd_quatf(angle: MacFraming.rest, axis: SIMD3<Float>(0, 1, 0))
        let width = [SIMD3<Float>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)].enumerated()
            .reduce(Float(0)) { $0 + abs(simd_dot(turned.act($1.element), right)) * half[$1.offset] }
        let scale = try #require(camera.camera?.orthographicScale)
        let filled = Double(width) / (scale * Double(aspect))
        #expect(filled > 0.95 && filled <= 1)
        let (_, showcase) = ProductScene.stage(shape: .book, asset: laptop())
        #expect(showcase.camera?.orthographicScale == MacFraming.showcase)
    }

    // #12：配对码填满六位自动提交，依赖输入先被收敛成至多六位 ASCII 数字。
    @Test func pairingCodeKeepsAtMostSixAsciiDigits() {
        #expect(MacDiscovery.pairingCode("12 34-56") == "123456")
        #expect(MacDiscovery.pairingCode("1234567") == "123456")
        #expect(MacDiscovery.pairingCode("１２３abc") == "")
        #expect(MacDiscovery.pairingCode("12") == "12")
    }

    // #12：连接流程进行中，面板始终跟着正在连接的那台 Mac，不被此前的邀请或预览顶替。
    @Test func panelFollowsTheConnectingMacBeforeAnyInvitation() {
        #expect(MacDiscovery.panel(linking: true, current: "Studio", invited: "Mini") == "Studio")
        #expect(MacDiscovery.panel(linking: false, current: nil, invited: "Mini") == "Mini")
        #expect(MacDiscovery.panel(linking: false, current: nil, invited: nil) == nil)
    }

    @Test func mostRecentMacLeadsWithoutReorderingTheOthers() {
        #expect(MacDiscovery.ordered(["A", "B", "C"], last: "C") == ["C", "A", "B"])
        #expect(MacDiscovery.ordered(["A", "B"], last: "C") == ["A", "B"])
    }

    @Test func discoveryNeverChoosesBetweenTwoMacsOrRepeatsAnInvitation() {
        #expect(MacDiscovery.invitation([], last: "", presented: false) == nil)
        #expect(MacDiscovery.invitation(["A", "B"], last: "", presented: false) == nil)
        #expect(MacDiscovery.invitation(["A"], last: "B", presented: false) == nil)
        #expect(MacDiscovery.invitation(["A"], last: "", presented: true) == nil)
        #expect(MacDiscovery.invitation(["A"], last: "", presented: false) == "A")
    }

    // #9 App 挂起后搜索会失效：回到前台必须重新搜索，且只有权限被拒时才归因于本地网络权限。
    @Test func searchRecoversAfterSuspensionAndOnlyBlamesPermissionWhenDenied() {
        var search = MacSearch()
        // 终态失败先自动重试一次，不显示失败页。
        let retries = search.observe(.failed(dns: -65569))
        #expect(retries)
        #expect(search.problem == nil)
        // 紧接着又失败才显示，原因不是权限。
        let retriesAgain = search.observe(.failed(dns: -65569))
        #expect(!retriesAgain)
        #expect(search.problem == .unavailable)
        // 回到前台时重新搜索。
        let resumes = search.activate()
        #expect(resumes)
        #expect(search.problem == nil)
        // 搜索正常时回到前台不打断它。
        _ = search.observe(.ready)
        let interrupts = search.activate()
        #expect(!interrupts)
        // 权限被拒单独归类；从设置授权回来后同样重新搜索。
        _ = search.observe(.waiting(dns: MacSearch.policyDenied))
        #expect(search.problem == .denied)
        let resumesAfterGrant = search.activate()
        #expect(resumesAfterGrant)
    }
}
