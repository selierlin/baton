import AppKit
import CoreGraphics

/// 菜单栏上的一个图标（不是 Baton 自己的）。
///
/// 这是「某一刻」的快照：`windowID` 每次启动都会变，跨启动的身份只认 `key`
/// （bundle id + 菜单项自己的标题）。标题来自 `kCGWindowName`，没有录屏权限时为空，
/// 那时只能按同 App 的出现次序区分——扫描结果全是「未知应用」就先查录屏权限。
public struct MenuBarIcon: Hashable, Sendable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let bundleID: String?
    public let ownerName: String?
    /// 菜单项自己的名字（如 `WiFi`、`BentoBox`），不是 App 名
    public let title: String
    public let frame: CGRect
    /// 跨启动稳定的身份。同一个 App 开了多个菜单项时，按从左到右的次序加后缀区分。
    public let key: String

    /// 图标所属 App 的名字。
    public var appName: String {
        if let app = NSRunningApplication(processIdentifier: ownerPID),
           let name = app.localizedName, !name.isEmpty {
            return name
        }
        return ownerName ?? bundleID ?? "未知应用"
    }

    /// 给用户看的完整名字。标题和 App 名相同时不重复。
    public var displayName: String {
        let title = title.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, title != appName else { return appName }
        return "\(appName) · \(title)"
    }

    public var appIcon: NSImage? {
        NSRunningApplication(processIdentifier: ownerPID)?.icon
    }
}

/// 枚举当前菜单栏上的图标。
///
/// 用公开的 `CGWindowListCopyWindowInfo` 筛 `statusWindow` 层（25），不碰私有 CGS 接口。
///
/// 注意必须包含屏幕外的窗口：被折叠（或被 Bartender 这类工具推走）的图标仍然在窗口列表里，
/// 只是 x 是负数。只查 on-screen 的话，折叠一次之后列表里就再也看不到它们，等于没法取消隐藏。
@MainActor
public enum MenuBarScanner {
    /// `kCGWindowLayer` 等常量是 CFString，在这个工具链里不能直接当 `[String: Any]` 的下标，用字面量。
    private static let layerKey = "kCGWindowLayer"
    private static let ownerPIDKey = "kCGWindowOwnerPID"
    private static let ownerNameKey = "kCGWindowOwnerName"
    private static let windowNumberKey = "kCGWindowNumber"
    private static let windowNameKey = "kCGWindowName"
    private static let boundsKey = "kCGWindowBounds"

    public static func scan() -> [MenuBarIcon] {
        let thickness = NSStatusBar.system.thickness
        guard let raw = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var found: [(windowID: CGWindowID, pid: pid_t, title: String, frame: CGRect)] = []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))

        for info in raw {
            guard let layer = info[layerKey] as? Int, layer == statusLevel else { continue }
            guard let pid = info[ownerPIDKey] as? pid_t, pid != ownPID else { continue }
            guard let windowID = info[windowNumberKey] as? CGWindowID else { continue }
            guard
                let boundsDict = info[boundsKey] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { continue }
            // 菜单栏项都紧贴屏幕顶部：y≈0、高度等于菜单栏。抽屉里的窗口、悬浮层都不满足。
            guard frame.minY >= -1,
                  frame.minY <= 2,
                  frame.height >= 10,
                  frame.height <= thickness + 6,
                  frame.width > 0
            else { continue }
            let title = (info[windowNameKey] as? String) ?? ""
            found.append((windowID, pid, title, frame))
        }

        found.sort { $0.frame.minX < $1.frame.minX }

        var seen: [String: Int] = [:]
        return found.map { entry in
            let app = NSRunningApplication(processIdentifier: entry.pid)
            let bundleID = app?.bundleIdentifier
            let base = "\(bundleID ?? app?.localizedName ?? "?")|\(entry.title)"
            let index = seen[base, default: 0]
            seen[base] = index + 1
            return MenuBarIcon(windowID: entry.windowID,
                               ownerPID: entry.pid,
                               bundleID: bundleID,
                               ownerName: app?.localizedName,
                               title: entry.title,
                               frame: entry.frame,
                               key: index == 0 ? base : "\(base)#\(index + 1)")
        }
    }

    /// 单独取一个窗口当前的位置，移动后回来核对用。
    public static func frame(of windowID: CGWindowID) -> CGRect? {
        guard
            let raw = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
            let info = raw.first,
            let boundsDict = info[boundsKey] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else { return nil }
        return frame
    }
}
