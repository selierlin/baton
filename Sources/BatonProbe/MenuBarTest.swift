import AppKit
import BatonCore
import CoreGraphics

/// 菜单栏折叠的端到端冒烟测试。
///
/// 直接驱动 `MenuBarFoldController`（和 Baton.app 用的是同一份代码），
/// 每一步都用真实的窗口几何来断言，不看返回值。
///
///   swift run baton-probe menubar
@MainActor
enum MenuBarTest {
    struct Snapshot {
        let frame: CGRect
        let pid: pid_t
        let own: Bool
        let name: String
        let width: CGFloat
    }

    static func run() async {
        print("== 菜单栏测试开始 ==")
        print("AX:", AXIsProcessTrusted(), "ScreenCapture:", CGPreflightScreenCaptureAccess())

        let controller = MenuBarFoldController()

        controller.setEnabled(true)
        try? await Task.sleep(for: .milliseconds(1_200))

        guard let divider = ownDividerFrame() else {
            print("✗ 分隔符没出现")
            controller.setEnabled(false)
            return
        }
        print(String(format: "分隔符 x=%.1f width=%.1f", divider.minX, divider.width))

        let icons = MenuBarScanner.scan().filter { !($0.bundleID?.hasPrefix("com.apple.") ?? false) }
        print("可管理图标 \(icons.count) 个：")
        for icon in icons {
            print(String(format: "  %7.1f  w=%4.0f  %@", icon.frame.minX, icon.frame.width, icon.key))
        }
        guard let leftmost = icons.map(\.frame.minX).min() else {
            print("✗ 没扫到图标")
            return
        }
        print(divider.minX <= leftmost + 1
              ? "✓ 分隔符在所有图标左边"
              : "✗ 分隔符不在最左：divider=\(divider.minX) leftmost=\(leftmost)")

        // 挑一个不在最右端、也不是 Baton 自己的图标来搬
        guard let victim = icons.last(where: { $0.bundleID != "com.selier.baton" }) ?? icons.last else {
            print("✗ 没有可搬的图标")
            return
        }
        print("测试目标：\(victim.key) @ x=\(victim.frame.minX)")

        // 1. 搬进折叠区
        do {
            try await controller.setHidden(victim, true)
        } catch {
            print("✗ 搬入失败：\(error)")
            return
        }
        try? await Task.sleep(for: .milliseconds(700))
        let afterHide = Geometry.current()
        let victimAfter = afterHide.first { $0.width == victim.frame.width && !$0.own && $0.pid == victim.ownerPID }
        if let victimAfter {
            let dividerNow = ownDividerFrame() ?? divider
            print(String(format: "搬入后图标 x=%.1f（分隔符 x=%.1f）", victimAfter.frame.minX, dividerNow.minX))
            print(victimAfter.frame.maxX <= dividerNow.minX ? "✓ 已到分隔符左侧" : "✗ 没进折叠区")
        } else {
            print("✗ 搬入后找不到图标窗口")
        }

        // 2. 收起
        controller.collapse()
        try? await Task.sleep(for: .milliseconds(900))
        let collapsed = Geometry.current()
        let hiddenOffscreen = collapsed.filter { $0.frame.minX < 0 && !$0.own }
        print("收起后屏幕外图标 \(hiddenOffscreen.count) 个")
        for icon in hiddenOffscreen.prefix(5) {
            print(String(format: "  x=%8.1f  %@", icon.frame.minX, icon.name))
        }
        print(hiddenOffscreen.isEmpty ? "✗ 收起没有藏掉任何图标" : "✓ 收起生效")

        // 3. 展开
        controller.expand()
        try? await Task.sleep(for: .milliseconds(900))
        let expanded = Geometry.current()
        let bodyVisible = expanded.filter { !$0.own && $0.frame.minX > 100 }
        print("展开后屏幕内图标 \(bodyVisible.count) 个")
        print(bodyVisible.count >= 2 ? "✓ 展开恢复" : "✗ 展开后图标没回来")

        // 4. 搬回来
        try? await controller.setHidden(victim, false)
        try? await Task.sleep(for: .milliseconds(700))
        let restored = Geometry.current()
        let back = restored.filter { !$0.own && $0.frame.minX > 100 }
        print("还原后屏幕内图标 \(back.count) 个")
        print(back.count >= bodyVisible.count ? "✓ 图标已搬回" : "✗ 搬回后数量不对")

        controller.setEnabled(false)
        try? await Task.sleep(for: .milliseconds(400))
        print("== 测试结束，分隔符已移除 ==")
    }

    // MARK: - 几何

    @MainActor
    private static var statusLevel: Int { Int(CGWindowLevelForKey(.statusWindow)) }

    /// 只看自己的状态栏窗口——分隔符是空的、没有标题，按 pid 认。
    private static func ownDividerFrame() -> CGRect? {
        Geometry.current().first { $0.own && $0.width < 20 }?.frame
    }

    enum Geometry {
        static func current() -> [Snapshot] {
            let thickness = NSStatusBar.system.thickness
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let raw = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            var out: [MenuBarTest.Snapshot] = []
            for info in raw {
                guard let layer = info["kCGWindowLayer"] as? Int,
                      layer == Int(CGWindowLevelForKey(.statusWindow)) else { continue }
                guard let pid = info["kCGWindowOwnerPID"] as? pid_t else { continue }
                guard let bounds = info["kCGWindowBounds"] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
                guard frame.height >= 10, frame.height <= thickness + 8 else { continue }
                let title = (info["kCGWindowName"] as? String) ?? ""
                let owner = (info["kCGWindowOwnerName"] as? String) ?? "?"
                out.append(Snapshot(frame: frame,
                                    pid: pid,
                                    own: pid == ownPID,
                                    name: title.isEmpty ? owner : "\(owner)·\(title)",
                                    width: frame.width))
            }
            return out.sorted { $0.frame.minX < $1.frame.minX }
        }
    }
}
