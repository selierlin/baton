import AppKit
import ApplicationServices

/// 设置 → 菜单栏：折叠开关 + 图标列表。
///
/// 列表里勾选 = 收进折叠区。收起后这些图标被分隔符顶出屏幕，
/// 鼠标移到菜单栏（或按热键）时临时展开。
@MainActor
final class MenuBarSettingsPage: NSView {
    var onChange: (() -> Void)?

    private let controller: MenuBarFoldController
    private let enableSwitch = NSSwitch()
    private let hoverSwitch = NSSwitch()
    private let conflictLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "没有找到可管理的图标。")
    private let permissionLabel = NSTextField(labelWithString: "")
    private let listStack = NSStackView()
    private var iconsByKey: [String: MenuBarIcon] = [:]

    init(controller: MenuBarFoldController) {
        self.controller = controller
        super.init(frame: .zero)
        build()
        reload()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(menuBarDidChange),
                                               name: .batonMenuBarDidChange,
                                               object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func reload() {
        enableSwitch.state = controller.isEnabled ? .on : .off
        hoverSwitch.state = controller.showOnHover ? .on : .off
        hoverSwitch.isEnabled = controller.isEnabled

        if let conflict = controller.conflictingManager {
            conflictLabel.stringValue = "检测到 \(conflict) 正在运行。两个菜单栏管理工具会互相抢位置，建议只留一个。"
            conflictLabel.isHidden = false
        } else {
            conflictLabel.isHidden = true
        }

        let trusted = AXIsProcessTrusted()
        permissionLabel.stringValue = trusted
            ? "隐藏/显示需要移动图标，靠模拟拖拽完成，个别 App 的图标可能不响应。"
            : "还没有「辅助功能」权限，勾选图标后无法移动。到 系统设置 → 隐私与安全性 → 辅助功能 里授权。"
        permissionLabel.textColor = trusted ? .secondaryLabelColor : .systemOrange

        rebuildList()
    }

    // MARK: - 搭建

    private func build() {
        enableSwitch.target = self
        enableSwitch.action = #selector(toggleEnabled)
        hoverSwitch.target = self
        hoverSwitch.action = #selector(toggleHover)

        conflictLabel.font = .systemFont(ofSize: 11)
        conflictLabel.textColor = .systemOrange
        conflictLabel.lineBreakMode = .byWordWrapping
        conflictLabel.maximumNumberOfLines = 2
        conflictLabel.isHidden = true

        permissionLabel.font = .systemFont(ofSize: 11)
        permissionLabel.textColor = .secondaryLabelColor
        permissionLabel.lineBreakMode = .byWordWrapping
        permissionLabel.maximumNumberOfLines = 2

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 4

        let refresh = NSButton(title: "刷新列表", target: self, action: #selector(refreshTapped))
        refresh.bezelStyle = .rounded
        let showAll = NSButton(title: "全部显示", target: self, action: #selector(showAllTapped))
        showAll.bezelStyle = .rounded
        let buttons = NSStackView(views: [refresh, showAll])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let controls = SettingsLayout.section("行为", [
            SettingsLayout.row("启用菜单栏图标管理",
                               detail: "勾选下面列表里的图标，把它们收进折叠区",
                               control: enableSwitch),
            SettingsLayout.row("悬停菜单栏时展开",
                               detail: "鼠标移到菜单栏上方临时显示被收起的图标",
                               control: hoverSwitch),
            SettingsLayout.plain(conflictLabel),
            SettingsLayout.plain(permissionLabel),
        ])

        let list = SettingsLayout.section("图标", [
            SettingsLayout.plain(emptyLabel),
            listStack,
            SettingsLayout.plain(buttons),
        ])

        SettingsLayout.install([controls, list], in: self)
    }

    private func rebuildList() {
        for view in listStack.arrangedSubviews {
            view.removeFromSuperview()
        }
        iconsByKey = Dictionary(uniqueKeysWithValues: controller.icons.map { ($0.key, $0) })

        for icon in controller.icons {
            listStack.addArrangedSubview(row(for: icon))
        }
        emptyLabel.isHidden = !controller.icons.isEmpty
    }

    private func row(for icon: MenuBarIcon) -> NSView {
        let check = NSButton(checkboxWithTitle: icon.displayName,
                             target: self,
                             action: #selector(toggleIcon(_:)))
        check.identifier = NSUserInterfaceItemIdentifier(icon.key)
        check.state = controller.isHidden(icon) ? .on : .off
        check.font = .systemFont(ofSize: 12)
        check.isEnabled = controller.isEnabled

        let imageView = NSImageView()
        imageView.image = icon.appIcon
        imageView.imageScaling = .scaleProportionallyDown
        imageView.widthAnchor.constraint(equalToConstant: 16).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let line = NSStackView(views: [imageView, check])
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 6
        line.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        return line
    }

    // MARK: - 动作

    @objc private func menuBarDidChange(_ note: Notification) {
        reload()
    }

    @objc private func toggleEnabled() {
        controller.setEnabled(enableSwitch.state == .on)
        onChange?()
    }

    @objc private func toggleHover() {
        controller.showOnHover = hoverSwitch.state == .on
        onChange?()
    }

    @objc private func refreshTapped() {
        controller.refresh()
    }

    @objc private func showAllTapped() {
        Task { await controller.showAll() }
    }

    @objc private func toggleIcon(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue, let icon = iconsByKey[key] else { return }
        let hide = sender.state == .on
        Task {
            do {
                try await controller.setHidden(icon, hide)
            } catch {
                sender.state = hide ? .off : .on
                showError(error)
            }
        }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "没能修改这个图标"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }
}
