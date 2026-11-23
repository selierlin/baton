import AppKit

/// 网站 / App 输入框规则设置页。
///
/// 网站规则 = 域名 + 输入法，整站生效；App 规则 = App + 可选输入框关键字 + 输入法。
/// 添加走「采集」：点按钮后 8 秒内切到目标。浏览器读到当前网站就弹编辑器；
/// App 里点一下那个输入框，App 名和 placeholder 自动填上，不用手抄无障碍文案。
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

    private var rows: [SiteRuleRow] = []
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
        captureNote.stringValue = "点按钮后 8 秒内切到浏览器或任意 App：浏览器读到当前网站就建规则；App 里点一下要设置的输入框。"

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
        if Self.signature(of: service.siteRules) != rulesSignature {
            rebuildRules()
            return
        }
        for row in rows {
            row.setLastHit(service.lastHit(ruleID: row.ruleID))
        }
    }

    private static func signature(of rules: [SiteRule]) -> String {
        rules.map { "\($0.id)=\($0.sourceID)" }.sorted().joined(separator: ";")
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

        let rules = service.siteRules
        rulesSignature = Self.signature(of: rules)
        countLabel.stringValue = rules.isEmpty
            ? "还没有规则。网站按域名一条；App 可以配多条，按输入框区分。"
            : "\(rules.count) 条规则（网站按域名，App 按输入框关键字）"
        captureButton.isEnabled = captureTimer == nil

        guard !rules.isEmpty else {
            rulesBox?.setEmptyText("点下面的「采集规则…」，8 秒内切到浏览器或目标 App。")
            return
        }

        let sources = service.installedSources
        let appNames = Self.appNames(for: rules)
        let ordered = rules.sorted {
            if $0.isAppRule != $1.isAppRule { return !$0.isAppRule }
            let l = $0.isAppRule ? (appNames[$0.app ?? ""] ?? $0.app ?? "") : $0.host
            let r = $1.isAppRule ? (appNames[$1.app ?? ""] ?? $1.app ?? "") : $1.host
            if l != r { return l.localizedStandardCompare(r) == .orderedAscending }
            return ($0.keyword ?? "") < ($1.keyword ?? "")
        }
        for rule in ordered {
            let title = rule.isAppRule
                ? (appNames[rule.app ?? ""] ?? rule.app ?? "未知 App")
                : rule.host
            let row = SiteRuleRow(rule: rule,
                                  title: title,
                                  sources: sources,
                                  missingName: service.isSourceAvailable(rule.sourceID)
                                      ? nil
                                      : (service.sourceName(id: rule.sourceID) ?? rule.sourceID))
            row.onSource = { [weak self] sourceID in
                service.setSiteRuleSource(id: rule.id, sourceID: sourceID)
                self?.onChange?()
            }
            row.onRemove = { [weak self] in
                service.removeSiteRule(id: rule.id)
                self?.reload()
                self?.onChange?()
            }
            addRow(row, to: rulesStack)
            rows.append(row)
        }
        refreshHits()
    }

    /// bundle id → App 名。已安装清单覆盖绝大多数情况，运行中的 App 兜住开发版和移动过的副本。
    private static func appNames(for rules: [SiteRule]) -> [String: String] {
        let ids = Set(rules.compactMap { $0.app })
        guard !ids.isEmpty else { return [:] }
        var names: [String: String] = [:]
        for entry in InstalledAppCatalog.shared.all where ids.contains(entry.bundleID) {
            names[entry.bundleID] = entry.name
        }
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, ids.contains(id), names[id] == nil else { continue }
            names[id] = app.localizedName ?? id
        }
        return names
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
            captureNote.stringValue = "没读到输入框。确认切到了 Chrome / Safari 或目标 App，并且窗口没被最小化。"
            return
        }

        updateCaptureNote()

        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              front.activationPolicy == .regular,
              let bundleID = front.bundleIdentifier else {
            return
        }

        // 浏览器：按域名切换。读到当前站点就够，不用点输入框——
        // 地址栏、网页输入框、正文都归到同一个域名
        if BrowserContextReader.isSupported(bundleID) {
            let context = BrowserContextReader.read(pid: front.processIdentifier, needHost: true)
            guard let host = context.host, !host.isEmpty else { return }
            stopCapture()
            presentEditor(scope: .site, host: host, keyword: nil, capturedField: false)
            return
        }

        // 普通 App：只认「焦点落在文本框」。读不到文案就退成整 App 规则——
        // 钉钉这类自绘 App 的聊天框一个文案属性都没有，不给回退就完全没法配
        let field = BrowserContextReader.readField(pid: front.processIdentifier)
        guard field.kind == .field else { return }
        stopCapture()
        let scope = SiteRuleEditorView.Scope.app(bundleID: bundleID,
                                                name: front.localizedName ?? bundleID)
        guard let label = field.label, !label.isEmpty else {
            presentEditor(scope: scope, host: "", keyword: nil, capturedField: false)
            return
        }
        presentEditor(scope: scope, host: "", keyword: label, capturedField: true)
    }

    private func updateCaptureNote() {
        guard let deadline = captureDeadline else { return }
        let left = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
        captureNote.stringValue = "已开始采集：还剩 \(left) 秒，去浏览器点一下要设置的输入框…"
    }

    private func stopCapture() {
        captureTimer?.invalidate()
        captureTimer = nil
        captureDeadline = nil
        captureButton.isEnabled = true
    }

    // MARK: - 编辑对话框

    private func presentEditor(scope: SiteRuleEditorView.Scope,
                               host: String,
                               keyword: String?,
                               capturedField: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        let isApp = scope.isApp
        let alert = NSAlert()
        alert.messageText = isApp
            ? (capturedField ? "新增 App 输入框规则（已采集输入框）" : "新增 App 输入框规则")
            : "新增网站规则"
        if isApp {
            alert.informativeText = capturedField
                ? "关键字按「包含」匹配输入框文案。同一个 App 可以配多条：聊天框一个源、搜索框另一个源。"
                : "这个输入框读不到提示文案，先按整 App 建：该 App 里没被更具体规则命中的输入框都用这个源。"
        } else {
            alert.informativeText = "整个网站的所有输入框都用这个源。App 里的某个输入框要单独设置，用 App 规则。"
        }
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.accessoryView = makeEditorView(scope: scope, host: host, keyword: keyword)

        guard alert.runModal() == .alertFirstButtonReturn,
              let editor = alert.accessoryView as? SiteRuleEditorView else { return }
        guard let service else { return }

        switch editor.scope {
        case .site:
            service.addSiteRule(SiteRule(host: editor.host,
                                         keyword: editor.keyword,
                                         sourceID: editor.sourceID))
        case .app(let bundleID, _):
            service.addSiteRule(SiteRule(app: bundleID,
                                         keyword: editor.keyword,
                                         sourceID: editor.sourceID))
        }
        reload()
        onChange?()
        captureNote.stringValue = "已添加 \(editor.scopeTitle)\(editor.keyword.isEmpty ? "" : " › \(editor.keyword)")"
    }

    private func makeEditorView(scope: SiteRuleEditorView.Scope,
                                host: String,
                                keyword: String?) -> SiteRuleEditorView {
        SiteRuleEditorView(scope: scope,
                           host: host,
                           keyword: keyword ?? "",
                           sources: service?.installedSources ?? [],
                           selected: service?.currentSourceID)
    }
}

// MARK: - 采集结果编辑

/// 三个字段的小面板：作用域 / 输入框关键字 / 输入法。
/// 用固定坐标而不是 Auto Layout：`NSAlert.accessoryView` 只认 frame，约束容易算出 0 高。
@MainActor
private final class SiteRuleEditorView: NSView {
    enum Scope: Equatable {
        /// 网站规则：域名可编辑
        case site
        /// App 输入框规则：bundle id 固定，界面上只显示 App 名
        case app(bundleID: String, name: String)

        var isApp: Bool {
            if case .app = self { return true }
            return false
        }

        var appName: String {
            if case .app(_, let name) = self { return name }
            return ""
        }
    }

    let scope: Scope
    let hostField = NSTextField()
    let keywordField = NSTextField()
    let sourcePopup = NSPopUpButton()

    var host: String { hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var keyword: String { keywordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var sourceID: String { (sourcePopup.selectedItem?.representedObject as? String) ?? "" }

    /// 回执文案用的作用域名
    var scopeTitle: String {
        switch scope {
        case .site: return host
        case .app(_, let name): return name
        }
    }

    init(scope: Scope, host: String, keyword: String, sources: [InputSourceInfo], selected: String?) {
        self.scope = scope
        // 网站规则只看域名；输入框关键字只有 App 规则用得上
        let rowHeight: CGFloat = 30
        let rowCount: CGFloat = scope.isApp ? 3 : 2
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: rowCount * rowHeight + 2))

        hostField.stringValue = scope.isApp ? scope.appName : host
        hostField.placeholderString = scope.isApp ? "" : "github.com"
        // App 规则的 bundle id 是采集来的，让用户手改只会改成不存在的值
        hostField.isEditable = !scope.isApp
        hostField.isSelectable = !scope.isApp
        if scope.isApp { hostField.textColor = .secondaryLabelColor }
        keywordField.stringValue = keyword
        keywordField.placeholderString = "输入框提示文案，如「搜索」"

        for source in sources {
            sourcePopup.addItem(withTitle: source.name)
            sourcePopup.lastItem?.representedObject = source.id
        }
        if let selected,
           let index = sourcePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == selected }) {
            sourcePopup.selectItem(at: index)
        }

        let rows: [(String, NSView)] = scope.isApp
            ? [("应用", hostField), ("输入框关键字", keywordField), ("输入法", sourcePopup)]
            : [("域名", hostField), ("输入法", sourcePopup)]
        let height = rowCount * rowHeight + 2
        for (offset, row) in rows.enumerated() {
            let top = height - 26 - CGFloat(offset) * rowHeight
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
private final class SiteRuleRow: NSStackView {
    var onSource: ((String) -> Void)?
    var onRemove: (() -> Void)?

    let ruleID: String

    private let popup = NSPopUpButton()
    private let hitLabel = NSTextField(labelWithString: "")
    private let ruleSourceID: String

    init(rule: SiteRule, title: String, sources: [InputSourceInfo], missingName: String? = nil) {
        self.ruleID = rule.id
        self.ruleSourceID = rule.sourceID
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)

        let host = NSTextField(labelWithString: title)
        host.font = .systemFont(ofSize: 12)
        host.lineBreakMode = .byTruncatingTail
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        host.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        let scope = NSTextField(labelWithString: rule.isSiteWide
                                ? rule.displayKeyword
                                : "含「\(rule.keyword ?? "")」")
        scope.font = .systemFont(ofSize: 11)
        scope.textColor = rule.isSiteWide ? .tertiaryLabelColor : .secondaryLabelColor
        scope.lineBreakMode = .byTruncatingTail
        scope.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scope.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true

        // 「上次命中」放这里：规则配好之后，用户唯一能确认它在工作的证据。
        // 固定宽度而不是跟着文案伸缩：每行字数不一样，一变就把右侧下拉框推得左右不齐
        hitLabel.font = .systemFont(ofSize: 10)
        hitLabel.alignment = .right
        hitLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hitLabel.widthAnchor.constraint(equalToConstant: 72).isActive = true
        setLastHit(nil)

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

        var line: [NSView] = [host, scope]

        // 「App」标出作用域是应用而不是网站：两类规则混在一列里，只靠名字分不清
        if rule.isAppRule {
            let badge = NSTextField(labelWithString: "App")
            badge.font = .systemFont(ofSize: 9)
            badge.textColor = .tertiaryLabelColor
            badge.toolTip = "这条规则只在 \(title) 里生效，按输入框文案区分"
            badge.setContentHuggingPriority(.required, for: .horizontal)
            line.append(badge)
        }

        line += [spacer, hitLabel, popup, remove]
        for view in line {
            addArrangedSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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
