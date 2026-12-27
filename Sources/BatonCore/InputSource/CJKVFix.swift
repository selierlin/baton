import CoreGraphics
import Foundation

/// 修「菜单栏已经显示新输入法，打字却还是旧布局」。
///
/// `TISSelectInputSource` 对中文这类输入源经常只改了全局选中项：输入法图标变了，
/// 但当前焦点所在的输入上下文没有真正切过去，键盘事件仍按上一个布局处理。
/// 再手动切一次就好了——说明系统自己的切换路径能完成激活。
///
/// 这里照 Input Source Pro（runjuu/InputSourcePro）的做法：先切到目标源，再切到一个
/// 非 CJKV 源，然后模拟系统的「选择上一个输入法」快捷键。快捷键走的是系统自己的
/// 切换路径，能把输入上下文真正带过去。macOS 15 上这是它默认的修复策略。
enum CJKVFix {
    /// 合成事件的标记。修饰键监听（P2）看到这个值要忽略，
    /// 否则修复发出去的 Command 轻敲会被当成用户按了快捷键。
    static let syntheticUserData: Int64 = 0x4241544F4E43564B // "BATONCVK"

    struct Shortcut {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    /// 从系统偏好里读「选择上一个输入法」（symbolichotkeys 里的 60）。
    /// 用户改过键位就按改后的发；没开或读不到时返回 nil，调用方退回普通切换。
    static func previousInputSourceShortcut() -> Shortcut? {
        guard let domain = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys"),
              let hotKeys = domain["AppleSymbolicHotKeys"] as? [String: Any],
              let item = hotKeys["60"] as? [String: Any],
              item["enabled"] as? Bool != false,
              let value = item["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Int],
              parameters.count >= 3,
              parameters[1] >= 0 else {
            return nil
        }
        return Shortcut(keyCode: CGKeyCode(parameters[1]),
                        flags: flags(fromCarbon: parameters[2]))
    }

    /// 发一次快捷键；末尾补一次 Command 轻敲，把修饰键状态清干净，
    /// 免得 Control 被系统认为还按着。同样照搬 Input Source Pro。
    static func post(_ shortcut: Shortcut) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source,
                                 virtualKey: shortcut.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source,
                               virtualKey: shortcut.keyCode, keyDown: false) else {
            return
        }
        down.flags = shortcut.flags
        up.flags = shortcut.flags
        down.setIntegerValueField(.eventSourceUserData, value: syntheticUserData)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticUserData)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            let cmd: CGKeyCode = 55
            if let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: cmd, keyDown: true),
               let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: cmd, keyDown: false) {
                cmdDown.flags = .maskCommand
                cmdUp.flags = []
                cmdDown.setIntegerValueField(.eventSourceUserData, value: syntheticUserData)
                cmdUp.setIntegerValueField(.eventSourceUserData, value: syntheticUserData)
                cmdDown.post(tap: .cghidEventTap)
                cmdUp.post(tap: .cghidEventTap)
            }
        }
    }

    static func flags(fromCarbon raw: Int) -> CGEventFlags {
        var flags = CGEventFlags()
        if raw & 131072 != 0 { flags.insert(.maskShift) }
        if raw & 262144 != 0 { flags.insert(.maskControl) }
        if raw & 524288 != 0 { flags.insert(.maskAlternate) }
        if raw & 1048576 != 0 { flags.insert(.maskCommand) }
        return flags
    }
}
