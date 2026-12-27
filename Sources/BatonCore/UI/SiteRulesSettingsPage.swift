import AppKit

/// 网站规则设置页。
///
/// 网站规则 = 域名 + 输入法，默认连子域一起生效。浏览器的地址栏和网页正文
/// 都归到同一个域名，不再按输入框区分。
/// 添加走「采集」：点按钮后 8 秒内切到浏览器，读到当前网站就弹编辑器。
@MainActor
final class SiteRulesSettingsPage: NSView {
    var onChange: (() -> Void)?

    private weak var service: InputSourceService?

    private let countLabel = NSTextField(labelWithString: "")
    private let rulesStack = NSStackView()
    private var rulesBox: SettingsListView!
    private let captureButton = NSButton(title: "采集规则…", target: nil, action: nil)
    private let captureNote = NSTextField(labelWithString: "")

    private var captureTimer: Timer?
    private var captureDeadline: Date?

    private var rows: [BrowserRuleRow] = []
    private var hitTimer: Timer?
    /// 规则表的指纹（id + 源）。导入配置等外部改动靠它发现变化并重建列表
    private var rulesSignature = ""

    private static let captureSeconds: TimeInterval = 8

    init(service: InputSourceService?) {
        self.service = service
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 搭建

    private func build() {
        countLabel.font = .systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor

        rulesStack.orientation = .vertical
        rulesStack.alignment = .leading
        rulesStack.spacing = 2
        let rulesBox = SettingsListView(height: 250, stack: rulesStack)
        self.rulesBox = rulesBox

        captureButton.bezelStyle = .rounded
        captureButton.controlSize = .small
        captureButton.target = self
        captureButton.action = #selector(beginCapture)

        captureNote.font = .systemFont(ofSize: 11)
        captureNote.textColor = .secondaryLabelColor
        captureNote.lineBreakMode = .byWordWrapping
        captureNote.maximumNumberOfLines = 2
        captureNote.stringValue = "点按钮后 8 秒内切到浏览器并打开目标网站，读到当前域名就建规则。"

        let buttonRow = NSStackView(views: [captureButton, captureNote])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10

        SettingsLayout.install([
            SettingsLayout.section("规则", [countRow(), rulesBox]),
            SettingsLayout.section("添加", [SettingsLayout.plain(buttonRow)]),
        ], in: self)
    }

    private func countRow() -> NSStackView {
        let stack = NSStackView(views: [countLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        return stack
    }

    // MARK: - 刷新

    func reload() {
        // 这一页也要判断「规则指向的源还在不在」，顺手对一次账
        service?.refreshSourceAvailability()
        rebuildRules()
    }

    /// 只用来看「上次命中」在走。设置窗口关掉就停，不常驻。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hitTimer?.invalidate()
            hitTimer = nil
        } else if hitTimer == nil {
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshHits() }
            }
            RunLoop.main.add(timer, forMode: .common)
            hitTimer = timer
            // 窗口是复用的，重新打开时列表可能已经被导入配置改过了
            reload()
        }
    }

    private func refreshHits() {
        guard let service else { return }
        // 导入配置等外部改动不会走本页的 reload，靠指纹发现变化把列表重建出来
        if Self.signature(of: service.browserRules) != rulesSignature {
            rebuildRules()
            return
        }
        for row in rows {
            row.setLastHit(service.lastHit(ruleID: row.ruleID))
        }
    }

    private static func signature(of rules: [InputSourceBrowserRule]) -> String {
        rules.map { "\($0.id)=\($0.sourceID)=\($0.disabled)" }
            .sorted()
            .joined(separator: ";")
    }

    private func rebuildRules() {
        clear(rulesStack)
        rulesBox?.setEmptyText(nil)
        rows.removeAll()

        guard let service else {
            countLabel.stringValue = "输入法服务未启动"
            rulesBox?.setEmptyText("输入法服务未启动")
            return
        }

        let rules = service.browserRules
        rulesSignature = Self.signature(of: rules)
        countLabel.stringValue = rules.isEmpty
            ? "还没有规则。一个域名一条，默认连子域一起生效。"
            : "\(rules.count) 条规则（按域名匹配）"
        captureButton.isEnabled = captureTimer == nil

        guard !rules.isEmpty else {
            rulesBox?.setEmptyText("点下面的「采集规则…」，8 秒内切到要设置的网站。")
            return
        }

        let sources = service.installedSources
        for rule in rules {
            let row = BrowserRuleRow(rule: rule,
                                     sources: sources,
                                     missingName: service.isSourceAvailable(rule.sourceID)
                                         ? nil
                                         : (service.sourceName(id: rule.sourceID) ?? rule.sourceID))
            row.onSource = { [weak self] sourceID in
                service.setBrowserRuleSource(id: rule.id, sourceID: sourceID)
                self?.onChange?()
            }
            row.onRemove = { [weak self] in
                service.removeBrowserRule(id: rule.id)
                self?.reload()
                self?.onChange?()
            }
            addRow(row, to: rulesStack)
            rows.append(row)
        }
        refreshHits()
    }

    private func addRow(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func clear(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    // MARK: - 采集

    @objc private func beginCapture() {
        guard service != nil, captureTimer == nil else { return }
        captureDeadline = Date().addingTimeInterval(Self.captureSeconds)
        captureButton.isEnabled = false
        NSSound.beep()

        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        captureTimer = timer
        updateCaptureNote()
    }

    private func captureTick() {
        guard let deadline = captureDeadline else { return }

        guard Date() < deadline else {
            stopCapture()
            captureNote.stringValue = "没读到网站。确认切到了 Chrome / Safari，并且窗口没被最小化。"
            return
        }

        updateCaptureNote()

        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              front.activationPolicy == .regular,
              let bundleID = front.bundleIdentifier,
              BrowserContextReader.isSupported(bundleID) else {
            return
        }

        let context = BrowserContextReader.read(pid: front.processIdentifier, needHost: true)
        guard let host = InputSourceHostNormalizer.normalize(context.host) else { return }
        stopCapture()
        presentEditor(host: host)
    }

    private func updateCaptureNote() {
        guard let deadline = captureDeadline else { return }
        let left = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
        captureNote.stringValue = "已开始采集：还剩 \(left) 秒，切到目标网站…"
    }

    private func stopCapture() {
        captureTimer?.invalidate()
        captureTimer = nil
        captureDeadline = nil
        captureButton.isEnabled = true
    }

    // MARK: - 编辑对话框

    private func presentEditor(host: String) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.messageText = "新增网站规则"
        alert.informativeText = "整个网站的所有输入框都用这个源。默认连子域一起生效。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.accessoryView = makeEditorView(host: host)

        guard alert.runModal() == .alertFirstButtonReturn,
              let editor = alert.accessoryView as? SiteRuleEditorView else { return }
        guard let service, let host = InputSourceHostNormalizer.normalize(editor.host) else { return }

        service.addBrowserRule(InputSourceBrowserRule(
            type: editor.includesSubdomains ? .domainSuffix : .domain,
            value: host,
            sourceID: editor.sourceID
        ))
        reload()
        onChange?()
        captureNote.stringValue = "已添加 \(host)"
    }

    private func makeEditorView(host: String) -> SiteRuleEditorView {
        SiteRuleEditorView(host: host,
                           sources: service?.installedSources ?? [],
                           selected: service?.currentSourceID)
    }
}

// MARK: - 采集结果编辑

/// 域名 / 是否含子域 / 输入法。用固定坐标而不是 Auto Layout：
/// `NSAlert.accessoryView` 只认 frame，约束容易算出 0 高。
@MainActor
private final class SiteRuleEditorView: NSView {
    let hostField = NSTextField()
    let subdomainCheck = NSButton(checkboxWithTitle: "包含子域", target: nil, action: nil)
    let sourcePopup = NSPopUpButton()

    var host: String { hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var includesSubdomains: Bool { subdomainCheck.state == .on }
    var sourceID: String { (sourcePopup.selectedItem?.representedObject as? String) ?? "" }

    init(host: String, sources: [InputSourceInfo], selected: String?) {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 92))

        hostField.stringValue = host
        hostField.placeholderString = "github.com"
        subdomainCheck.state = .on
        subdomainCheck.font = .systemFont(ofSize: 11)

        for source in sources {
            sourcePopup.addItem(withTitle: source.name)
            sourcePopup.lastItem?.representedObject = source.id
        }
        if let selected,
           let index = sourcePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == selected }) {
            sourcePopup.selectItem(at: index)
        }

        let rows: [(String, NSView)] = [
            ("域名", hostField),
            ("匹配", subdomainCheck),
            ("输入法", sourcePopup),
        ]
        let height: CGFloat = 92
        for (offset, row) in rows.enumerated() {
            let top = height - 26 - CGFloat(offset) * 30
            let label = NSTextField(labelWithString: row.0)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 0, y: top + 3, width: 84, height: 18)
            addSubview(label)

            let control = row.1
            control.frame = NSRect(x: 90, y: top, width: 250, height: 24)
            addSubview(control)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 一行规则

@MainActor
private final class BrowserRuleRow: NSStackView {
    var onSource: ((String) -> Void)?
    var onRemove: (() -> Void)?

    let ruleID: String

    private let popup = NSPopUpButton()
    private let hitLabel = NSTextField(labelWithString: "")
    private let ruleSourceID: String

    init(rule: InputSourceBrowserRule, sources: [InputSourceInfo], missingName: String? = nil) {
        self.ruleID = rule.id
        self.ruleSourceID = rule.sourceID
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)

        let host = NSTextField(labelWithString: rule.value)
        host.font = .systemFont(ofSize: 12)
        host.lineBreakMode = .byTruncatingTail
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        host.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        let scope = NSTextField(labelWithString: Self.scopeText(for: rule))
        scope.font = .systemFont(ofSize: 11)
        scope.textColor = rule.disabled ? .tertiaryLabelColor : .secondaryLabelColor
        scope.lineBreakMode = .byTruncatingTail
        scope.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scope.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true

        // 「上次命中」放这里：规则配好之后，用户唯一能确认它在工作的证据。
        // 固定宽度而不是跟着文案伸缩：每行字数不一样，一变就把右侧下拉框推得左右不齐
        hitLabel.font = .systemFont(ofSize: 10)
        hitLabel.alignment = .right
        hitLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hitLabel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        setLastHit(rule.lastUsed)

        popup.font = .systemFont(ofSize: 11)
        popup.controlSize = .small
        popup.target = self
        popup.action = #selector(sourceChanged)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: 130).isActive = true

        for source in sources {
            popup.addItem(withTitle: source.name)
            popup.lastItem?.representedObject = source.id
        }
        if let index = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == rule.sourceID }) {
            popup.selectItem(at: index)
        } else {
            // 源被卸载了：显式说出来，别静默显示成别的输入法。名字可能很长，toolTip 里留全的
            popup.addItem(withTitle: "已卸载：\(missingName ?? "未知")")
            popup.lastItem?.representedObject = rule.sourceID
            popup.lastItem?.toolTip = "\(missingName ?? rule.sourceID) 已不在系统输入法列表里，这条规则暂时不生效"
            popup.selectItem(at: popup.numberOfItems - 1)
        }

        let remove = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "删除")!,
                              target: nil, action: nil)
        remove.bezelStyle = .inline
        remove.isBordered = false
        remove.target = self
        remove.action = #selector(removeTapped)
        remove.translatesAutoresizingMaskIntoConstraints = false
        remove.widthAnchor.constraint(equalToConstant: 16).isActive = true

        // 域名和范围靠左，下拉框整列靠右：一屏十几条时，眼睛扫的是同一列的输入法名字。
        // 弹簧优先级压到最低，文案太长时先挤它，再截断域名
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        for view in [host, scope, spacer, hitLabel, popup, remove] as [NSView] {
            addArrangedSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func scopeText(for rule: InputSourceBrowserRule) -> String {
        if rule.disabled { return "已停用" }
        switch rule.type {
        case .domainSuffix:
            return "含子域"
        case .domain:
            return "仅此域名"
        case .urlRegex:
            return "正则"
        }
    }

    /// 只改文案，不重建视图：设置窗口开着时也能看到命中时间在走，而且不会把打开的下拉框顶掉。
    func setLastHit(_ date: Date?) {
        hitLabel.stringValue = Self.hitText(date)
        hitLabel.textColor = date == nil ? .tertiaryLabelColor : .secondaryLabelColor
        hitLabel.toolTip = date.map { "最近一次因为这条规则换了输入法：\(Self.stamp.string(from: $0))" }
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private static func hitText(_ date: Date?) -> String {
        guard let date else { return "未命中过" }
        let seconds = Date().timeIntervalSince(date)
        if seconds < 45 { return "刚刚命中" }
        return Self.relative.localizedString(for: date, relativeTo: Date())
    }

    @objc private func sourceChanged() {
        guard let id = popup.selectedItem?.representedObject as? String,
              id != ruleSourceID else { return }
        onSource?(id)
    }

    @objc private func removeTapped() {
        onRemove?()
    }
}
