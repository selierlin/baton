import AppKit
import CoreGraphics

public extension Notification.Name {
    /// 菜单栏图标列表或折叠状态变了，设置页据此重画。
    static let batonMenuBarDidChange = Notification.Name("BatonMenuBarDidChange")
}

/// 菜单栏图标的折叠管理。
///
/// 机制和 Bartender / Ice 同一套：放一个自己的空状态栏项当「分隔符」，
/// 收起时把它的长度撑到 10000pt，分隔符左侧的图标就被挤出屏幕；展开时收回 1pt。
///
/// 区别在于分隔符放在**图标区最左边**（preferred position 给一个很大的值），
/// 这样默认谁都不藏：只有用户勾了「隐藏」的图标会被搬到分隔符左边。
/// 比起「放最右边 = 默认藏掉全部」，这个默认状态安全得多，也不用挪 Baton 自己的图标。
@MainActor
public final class MenuBarFoldController {
    public static let dividerAutosaveName = "BatonFoldDivider"

    /// 收起时撑到的长度。够大就行，系统会按屏幕宽度截断。
    private static let expandedLength: CGFloat = 10_000
    /// 展开时保留 1pt：完全 0 长的状态栏项拿不到窗口，后续就没法按它的位置算折叠区。
    private static let collapsedLength: CGFloat = 1
    /// 把分隔符推到图标区最左边。preferred position 越小越靠右，所以取一个远大于常规值的数。
    private static let leftmostPosition = 99_999

    private enum Key {
        static let enabled = "BatonMenuBarEnabled"
        static let showOnHover = "BatonMenuBarShowOnHover"
        static let collapsed = "BatonMenuBarCollapsed"
        static let hiddenKeys = "BatonMenuBarHiddenKeys"
    }

    public private(set) var icons: [MenuBarIcon] = []
    public private(set) var isCollapsed = false
    public private(set) var isEnabled: Bool
    /// 折叠区（分隔符左侧）的图标 key。
    public private(set) var hiddenKeys: Set<String>
    /// 检测到的其他菜单栏管理工具，两个一起开必然互相抢位置。
    public private(set) var conflictingManager: String?

    public var showOnHover: Bool {
        didSet {
            UserDefaults.standard.set(showOnHover, forKey: Key.showOnHover)
            if showOnHover { installHoverMonitors() } else { removeHoverMonitors() }
        }
    }

    /// 状态变化回调（菜单项标题、设置页刷新都靠它）。
    public var onChange: (() -> Void)?

    private var divider: NSStatusItem?
    private var positionRetries = 0
    private var hoverMonitors: [Any] = []
    private var collapseWorkItem: DispatchWorkItem?

    public init() {
        let defaults = UserDefaults.standard
        self.isEnabled = defaults.bool(forKey: Key.enabled)
        self.showOnHover = defaults.object(forKey: Key.showOnHover) as? Bool ?? true
        self.hiddenKeys = Set(defaults.stringArray(forKey: Key.hiddenKeys) ?? [])
        self.isCollapsed = defaults.bool(forKey: Key.collapsed)
    }

    // MARK: - 生命周期

    public func start() {
        refresh()
        guard isEnabled else { return }
        installDivider()
        if showOnHover { installHoverMonitors() }
        // 上次退出时是收起状态：等分隔符的窗口建好再收，否则长度设置会被布局吞掉
        if isCollapsed, !hiddenKeys.isEmpty {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.collapse()
            }
        }
    }

    public func stop() {
        removeHoverMonitors()
        collapseWorkItem?.cancel()
        if let divider {
            NSStatusBar.system.removeStatusItem(divider)
        }
        divider = nil
    }

    // MARK: - 开关

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Key.enabled)

        if enabled {
            installDivider()
            if showOnHover { installHoverMonitors() }
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                self?.refresh()
            }
        } else {
            expand()
            removeHoverMonitors()
            if let divider {
                NSStatusBar.system.removeStatusItem(divider)
            }
            divider = nil
        }
        onChange?()
        notifyChange()
    }

    // MARK: - 扫描

    public func refresh() {
        detectConflict()
        icons = MenuBarScanner.scan().filter { icon in
            // 系统自己的项（时钟、控制中心…）挪不动，混进列表只会让用户白勾
            !(icon.bundleID?.hasPrefix("com.apple.") ?? false)
        }
        if isEnabled, !isCollapsed, dividerFrame != nil {
            syncHiddenKeysWithGeometry()
        }
        onChange?()
        notifyChange()
    }

    private func detectConflict() {
        let known: [String: String] = [
            "com.surteesstudios.Bartender": "Bartender",
            "com.jordanbaird.Ice": "Ice",
        ]
        conflictingManager = NSWorkspace.shared.runningApplications
            .compactMap { app in app.bundleIdentifier.flatMap { known[$0] } }
            .first
    }

    /// 展开状态下，图标在分隔符哪边就是哪边——用户手动 ⌘-拖过也能对上。
    private func syncHiddenKeysWithGeometry() {
        guard let dividerFrame else { return }
        var next = hiddenKeys
        for icon in icons {
            if icon.frame.maxX <= dividerFrame.minX {
                next.insert(icon.key)
            } else {
                next.remove(icon.key)
            }
        }
        guard next != hiddenKeys else { return }
        hiddenKeys = next
        saveHiddenKeys()
    }

    // MARK: - 折叠 / 展开

    public func toggle() {
        guard isEnabled else { return }
        isCollapsed ? expand() : collapse()
    }

    public func collapse() {
        guard isEnabled, let divider, !hiddenIcons.isEmpty else { return }
        collapseWorkItem?.cancel()
        divider.length = Self.expandedLength
        isCollapsed = true
        UserDefaults.standard.set(true, forKey: Key.collapsed)
        onChange?()
        notifyChange()
    }

    public func expand() {
        guard isCollapsed || divider?.length != Self.collapsedLength else { return }
        divider?.length = Self.collapsedLength
        isCollapsed = false
        UserDefaults.standard.set(false, forKey: Key.collapsed)
        onChange?()
        notifyChange()
    }

    // MARK: - 单个图标

    /// 折叠区里的图标（收起后看不见的那批）。
    public var hiddenIcons: [MenuBarIcon] {
        icons.filter { hiddenKeys.contains($0.key) }
    }

    public func isHidden(_ icon: MenuBarIcon) -> Bool {
        hiddenKeys.contains(icon.key)
    }

    /// 勾上「隐藏」= 搬到分隔符左边；取消 = 搬回右边。
    public func setHidden(_ icon: MenuBarIcon, _ hidden: Bool) async throws {
        guard isEnabled else { throw MenuBarMoveError.unsupported }
        if isCollapsed {
            expand()
            try await Task.sleep(for: .milliseconds(200))
        }
        guard let frame = dividerFrame else { throw MenuBarMoveError.windowNotFound }

        let targetX: CGFloat
        if hidden {
            // 分隔符左边：目标点再往左让出图标半个身位，落点才会在分隔符外侧
            targetX = frame.minX - max(icon.frame.width, 12) / 2 - 8
        } else {
            targetX = frame.maxX + max(icon.frame.width, 12) / 2 + 8
        }
        try await MenuBarIconMover.move(icon,
                                        toX: targetX,
                                        targetWindowID: divider?.button?.window.map { CGWindowID($0.windowNumber) })

        if hidden {
            hiddenKeys.insert(icon.key)
        } else {
            hiddenKeys.remove(icon.key)
        }
        saveHiddenKeys()
        try await Task.sleep(for: .milliseconds(150))
        refresh()
    }

    /// 把折叠区里的全部图标搬回来。
    public func showAll() async {
        expand()
        for icon in hiddenIcons {
            try? await setHidden(icon, false)
        }
    }

    // MARK: - 分隔符

    private var dividerFrame: CGRect? {
        divider?.button?.window?.frame
    }

    private func installDivider() {
        guard divider == nil else { return }
        let key = "NSStatusItem Preferred Position \(Self.dividerAutosaveName)"
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(Self.leftmostPosition, forKey: key)
        }

        let item = NSStatusBar.system.statusItem(withLength: Self.collapsedLength)
        item.autosaveName = Self.dividerAutosaveName
        item.button?.title = ""
        item.button?.image = nil
        item.button?.toolTip = nil
        divider = item

        // 位置不是立刻生效的，下一轮 runloop 再确认一次；不在最左边就把存的值改大重试
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.validateDividerPosition()
        }
    }

    /// 分隔符必须在所有图标左边，否则一收起会连常显图标一起藏掉。
    private func validateDividerPosition() {
        // 已经有藏在左边的图标时，分隔符「不在最左」是正常的
        guard hiddenKeys.isEmpty else { return }
        guard let dividerFrame, !icons.isEmpty else { return }
        let leftmost = icons.map(\.frame.minX).min() ?? 0
        guard dividerFrame.minX > leftmost + 1 else { return }
        // 只重试一次：preferred position 是系统给的建议值，可能被夹到上限，重试也未必更左
        guard positionRetries < 1 else { return }
        positionRetries += 1
        UserDefaults.standard.set(Self.leftmostPosition * 2,
                                  forKey: "NSStatusItem Preferred Position \(Self.dividerAutosaveName)")
        // 位置只在创建时读取，只能重建分隔符
        if let divider {
            NSStatusBar.system.removeStatusItem(divider)
        }
        divider = nil
        installDivider()
    }

    // MARK: - 悬停展开

    private var menuBarThickness: CGFloat { NSStatusBar.system.thickness }

    private var isMouseInMenuBar: Bool {
        let location = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }) ?? NSScreen.main else {
            return false
        }
        return location.y >= screen.frame.maxY - menuBarThickness
    }

    private func installHoverMonitors() {
        guard isEnabled, hoverMonitors.isEmpty else { return }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hoverTick() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.hoverTick()
            return event
        }
        hoverMonitors = [global, local].compactMap { $0 }
    }

    private func removeHoverMonitors() {
        for monitor in hoverMonitors {
            NSEvent.removeMonitor(monitor)
        }
        hoverMonitors = []
        collapseWorkItem?.cancel()
        collapseWorkItem = nil
    }

    private func hoverTick() {
        guard isEnabled else { return }
        if isMouseInMenuBar {
            collapseWorkItem?.cancel()
            collapseWorkItem = nil
            if isCollapsed {
                expand()
            }
        } else if !isCollapsed {
            scheduleCollapse()
        }
    }

    private func scheduleCollapse() {
        guard collapseWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.collapseWorkItem = nil
            guard !self.isMouseInMenuBar, !self.isCollapsed else { return }
            self.collapse()
        }
        collapseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    // MARK: - 落盘 / 通知

    private func saveHiddenKeys() {
        UserDefaults.standard.set(Array(hiddenKeys), forKey: Key.hiddenKeys)
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: .batonMenuBarDidChange, object: nil)
    }
}
