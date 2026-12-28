import AppKit
import ScreenCaptureKit

/// 读取每块屏幕正在显示的壁纸，用在主窗口的屏幕缩略图里，也发给正在观看这台 Mac 的另一台 Mac。只留在内存中。
/// 只采集壁纸所在的系统窗口，画面不含桌面图标和其他窗口。NSWorkspace 的壁纸地址对动态壁纸会返回系统默认图，因此不用。
@MainActor enum Wallpaper {
    private nonisolated static let side = 640

    struct Layer: Equatable {
        let owner: String
        let title: String
        let frame: CGRect
    }

    /// 铺满这块屏幕的壁纸窗口。先用壁纸服务自己的窗口，没有时用窗口管理器的那一层。
    nonisolated static func index(in layers: [Layer], covering bounds: CGRect) -> Int? {
        layers.firstIndex { $0.owner == "com.apple.wallpaper.agent" && $0.frame == bounds }
            ?? layers.firstIndex { $0.owner == "com.apple.WindowManager" && $0.title == "Wallpaper" && $0.frame == bounds }
    }

    /// 没有屏幕录制权限时返回空，不为此请求权限。
    static func current(_ screens: [UInt32]) async -> [UInt32: CGImage] {
        guard CGPreflightScreenCaptureAccess(),
              let windows = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).windows else { return [:] }
        let layers = windows.map { Layer(owner: $0.owningApplication?.bundleIdentifier ?? "", title: $0.title ?? "", frame: $0.frame) }
        var pictures = [UInt32: CGImage]()
        for id in screens {
            let bounds = CGDisplayBounds(id)
            guard !Task.isCancelled, bounds.width > 0, let index = index(in: layers, covering: bounds) else { continue }
            let config = SCStreamConfiguration()
            config.width = side
            config.height = max(1, Int(CGFloat(side) * bounds.height / bounds.width))
            config.showsCursor = false
            pictures[id] = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: windows[index]), configuration: config)
        }
        return pictures
    }

    nonisolated static func encode(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    /// 对方发来的图片不论多大，都只按缩略图尺寸解码。
    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side,
        ] as CFDictionary)
    }
}
