import AppKit
import Carbon
import os

/// 按前台 App 自动切换输入法。
///
/// 两类数据：
/// - **记忆**：离开某个 App 时记下当时的源，回来就切回去。这是主体行为，无需配置。
/// - **规则**：显式指定某个 App 固定用哪个源，优先于记忆。
///
/// 没有规则也没有记忆时不干预——强行切回某个"默认源"会和用户的手动切换打架。
@MainActor
public final class InputSourceService {
    public private(set) var settings: InputSourceSettings

    private let hub: EventHub
    private let catalog = InputSourceCatalog()
    private let store: InputSourceStore
    private let log = Logger(subsystem: "com.selier.baton", category: "inputsource")

    private var task: Task<Void, Never>?
    private var pendingSwitch: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    /// 输入法启用/停用列表变了（装了新输入法、卸载旧的）
    private var availabilityObserver: NSObjectProtocol?
    private var lastKey: String?
    private let focusWatcher = BrowserFocusWatcher()
    /// 焦点此刻是不是在浏览器地址栏。地址栏里切源是临时行为，不能写进 App 记忆
    private var inAddressBar = false
    /// 当前源是不是被地址栏 / 网站规则定下的。这时的源不代表用户对这个 App 的习惯，
    /// 记进记忆会把它冲掉（比如 GitHub 里写中文评论，会把 GitHub 的记忆写死成中文）
    private var suppressMemory = false
    /// 上一次处理过的焦点元素身份。用来判断「文案没了」是同一个框的事情，还是换了框
    private var lastFieldKey: String?
    /// 上一次「我们自己换的源」。换源通知分不清是谁换的，靠它把 Baton 自己的动作排掉，
    /// 否则进输入框时自动切的那一下会被当成用户手动切换写进 App 记忆
    private var lastSelfSwitchAt: Date?
    /// 上一次我们想切到哪个源。切换后的通知到达时源已经不是它，说明被弹回了
    private var lastSelfTarget: String?
    /// 我们切完之后、源被别人改掉的时刻。用来区分「系统弹回」和「用户自己换回来」
    private var lastExternalOverrideAt: Date?
    /// 上一次把「规则命中时间」写盘的时刻。命中可能很频繁，按小时节流
    private var lastHitPersistAt: Date?
    /// 当前系统里能选、已启用的源 ID。缓存起来，UI 每次刷新不必重新问 TIS
    private var installedIDs: Set<String> = []
    /// 每次切换 +1。延迟回读只在「还是同一次切换」时才作数，
    /// 否则连续切两次时，前一次的回读会在第二次已经切完之后误报失败。
    private var switchSerial = 0

    /// 配置里引用了、但系统里现在找不到的源。换输入法后旧配置会落到这里
    public private(set) var missingSources: [MissingSource] = []

    public init(hub: EventHub, directory: URL? = nil) throws {
        self.hub = hub
        self.store = try InputSourceStore(directory: directory)
        self.settings = store.load()
        // 旧版本自动学出来的字段级规则不再支持，启动时清一次
        dropLearnedRules()
        // 网站规则改成只按域名生效，旧的多条输入框规则合成一条
        mergeSiteRules()
        // 启动时对一次账：Baton 没运行时换掉的输入法，通知没送到过
        refreshSourceAvailability()
    }

    public var isEnabled: Bool { settings.enabled }
    public var currentSourceID: String? { catalog.currentID }
    public var currentSourceName: String? { catalog.currentName }
    public var installedSources: [InputSourceInfo] { catalog.all }
    public var memory: [String: String] { settings.memory }
    public var rules: [String: String] { settings.rules }
    public var ignoredApps: Set<String> { settings.ignored }
    public var switchDelayMs: Int { settings.switchDelayMs }
    public var addressBarSourceID: String? { settings.addressBarSourceID }

    public func sourceName(id: String) -> String? {
        // 先查缓存：源被卸载后 TIS 里已经没有了，但配置里还引用着，得能说出它叫什么
        settings.sourceNames[id] ?? installedSources.first { $0.id == id }?.name
    }

    public func isSourceAvailable(_ id: String) -> Bool {
        installedIDs.contains(id)
    }

    public func start() {
        guard task == nil else { return }

        // 启动时不切换：用户此刻可能正在输入，替他把源改掉很突兀
        lastKey = Self.key(for: NSWorkspace.shared.frontmostApplication)

        task = Task { [weak self] in
            guard let self else { return }
            for await event in hub.events(buffering: 8) {
                if case .frontAppChanged(let app) = event {
                    handleFrontApp(app)
                }
            }
        }

        // 用户手动切换时也要更新记忆，否则「我在这个 App 里换过一次」会被下次切 App 覆盖
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSelectedSourceChanged()
            }
        }

        // 装/卸/启停输入法。只在真的变了才发，比定时扫一遍省得多
        availabilityObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // 通知可能早于 TIS 列表更新，稍等一下再对账
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                MainActor.assumeIsolated {
                    self?.refreshSourceAvailability()
                }
            }
        }

        log.info("输入法记忆已启用（\(self.settings.memory.count) 条记忆，\(self.settings.rules.count) 条规则）")

        syncFocusWatcher()
    }

    public func stop() {
        task?.cancel()
        task = nil
        pendingSwitch?.cancel()
        pendingSwitch = nil
        focusWatcher.stop()
        inAddressBar = false
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        observer = nil
        if let availabilityObserver {
            DistributedNotificationCenter.default().removeObserver(availabilityObserver)
        }
        availabilityObserver = nil
    }

    // MARK: - 对外操作

    public func setEnabled(_ enabled: Bool) {
        settings.enabled = enabled
        persist()
        syncFocusWatcher()
    }

    /// 导入配置时整份替换。字段之间互相牵连（enabled / 规则 / 记忆 / 网站规则），
    /// 逐个 setter 拼不出一份「原样」，所以给一个整份入口。
    public func replaceSettings(_ new: InputSourceSettings) {
        settings = new
        // 导入的可能是别的机器上的旧配置：先清掉自动学习规则、合并网站规则、再对一次输入法可用性
        dropLearnedRules()
        mergeSiteRules()
        refreshSourceAvailability()
        persist()
        syncFocusWatcher()
    }

    /// 传 nil 关掉地址栏规则。
    public func setAddressBarSource(_ sourceID: String?) {
        settings.addressBarSourceID = sourceID
        persist()
        syncFocusWatcher()
    }

    // MARK: - 网站规则

    public var siteRules: [SiteRule] { settings.siteRules }

    /// 只属于某个 App 的输入框规则（钉钉的搜索框、飞书的聊天框）。
    /// 网站规则和它们存在同一个数组里，靠 `app` 区分作用域。
    public var appFieldRules: [SiteRule] { settings.siteRules.filter(\.isAppRule) }

    /// 这条 App 规则属于哪个 App，给界面显示名字用
    public var appFieldBundleIDs: Set<String> { Set(settings.siteRules.compactMap { $0.app }) }

    /// 网站规则一个域名一条，App 规则「同一个 App + 关键字」一条，重复添加等于改源。
    public func addSiteRule(_ rule: SiteRule) {
        var normalized = rule
        if let app = rule.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            normalized.app = app
            normalized.host = ""
            normalized.keyword = (rule.keyword?.isEmpty ?? true) ? nil : rule.keyword
        } else {
            normalized.app = nil
            let host = SiteRuleMatcher.normalizeHost(rule.host) ?? rule.host
            guard !host.isEmpty else { return }
            normalized.host = host
            // 浏览器按链接级别切换，输入框关键字对网站规则不生效
            normalized.keyword = nil
        }
        guard !normalized.sourceID.isEmpty else { return }

        settings.siteRules.removeAll { $0.id == normalized.id }
        settings.siteRules.append(normalized)
        persist()
        syncFocusWatcher()
    }

    public func removeSiteRule(id: String) {
        let before = settings.siteRules.count
        settings.siteRules.removeAll { $0.id == id }
        guard settings.siteRules.count != before else { return }
        persist()
        syncFocusWatcher()
    }

    public func setSiteRuleSource(id: String, sourceID: String) {
        guard let index = settings.siteRules.firstIndex(where: { $0.id == id }) else { return }
        settings.siteRules[index].sourceID = sourceID
        persist()
    }

    /// 这条规则最近一次命中是什么时候。nil = 从没命中过（重启后仍保留，不归零）。
    public func lastHit(ruleID: String) -> Date? {
        settings.siteRules.first { $0.id == ruleID }?.lastUsed
    }

    /// 记一次命中。写盘按小时节流：每进一次输入框就可能命中一次，
    /// 次次落盘没必要，设置页显示到分钟级就够用了。
    /// `internal` + `now` 参数是为了让测试能验证节流。
    func noteRuleHit(_ id: String, now: Date = Date()) {
        guard let index = settings.siteRules.firstIndex(where: { $0.id == id }) else { return }
        settings.siteRules[index].lastUsed = now
        if let lastHitPersistAt, now.timeIntervalSince(lastHitPersistAt) < 3600 { return }
        lastHitPersistAt = now
        persist()
    }

    /// 网站规则现在只按域名生效。旧配置里同一个域名可能有多条带输入框关键字的行，
    /// 合并成一条：优先保留最近命中过的，都没命中过就保留最后添加的那条。
    private func mergeSiteRules() {
        let before = settings.siteRules
        var indexByHost: [String: Int] = [:]
        var result: [SiteRule] = []
        for rule in before {
            guard rule.app == nil else {
                result.append(rule)
                continue
            }
            guard let host = SiteRuleMatcher.normalizeHost(rule.host) else { continue }
            var normalized = rule
            normalized.host = host
            normalized.keyword = nil
            if let index = indexByHost[host] {
                let existing = result[index]
                if (rule.lastUsed ?? .distantPast) > (existing.lastUsed ?? .distantPast) {
                    result[index] = normalized
                }
            } else {
                indexByHost[host] = result.count
                result.append(normalized)
            }
        }
        guard result != before else { return }
        settings.siteRules = result
        persist()
        let removed = before.count - result.count
        ActionLog.state("input.cleanup",
                        removed > 0
                            ? "网站规则改为按域名生效，合并掉 \(removed) 条输入框规则"
                            : "网站规则改为按域名生效，清掉输入框关键字")
    }

    /// 字段级规则现在一律手动指定，旧版本自动学出来的行在启动时清掉。
    /// 手工采集 / 填写的规则没有 `learned` 标记，原样保留。
    private func dropLearnedRules() {
        let before = settings.siteRules.count
        settings.siteRules.removeAll { $0.learned == true }
        let removed = before - settings.siteRules.count
        guard removed > 0 else { return }
        persist()
        ActionLog.state("input.cleanup", "删除 \(removed) 条自动学习规则")
        log.info("清理 \(removed) 条自动学习规则")
    }

    /// 地址栏 / 网站规则 / App 输入框规则都要靠轮询焦点，一条都没配就一点开销都不产生。
    /// 不在这里判断辅助功能权限：用户可能开着设置页去授权，权限到手后应当立刻生效，
    /// 读不到时 `BrowserContextReader` 自己会快速返回 unknown。
    private func syncFocusWatcher() {
        // 浏览器那条链只在配了地址栏或网站规则时才需要；App 规则另走一套
        let browserRules = settings.siteRules.filter { $0.app == nil }
        let hasBrowserWork = settings.addressBarSourceID != nil || !browserRules.isEmpty
        let appIDs = Set(settings.siteRules.compactMap { $0.app })
        let shouldRun = settings.enabled && (hasBrowserWork || !appIDs.isEmpty)

        focusWatcher.watchesBrowsers = hasBrowserWork
        focusWatcher.needsHost = !browserRules.isEmpty
        focusWatcher.appBundleIDs = appIDs

        if shouldRun {
            focusWatcher.onChange = { [weak self] context, key in
                self?.handleFocusContext(context, key: key)
            }
            focusWatcher.start()
        } else {
            focusWatcher.stop()
            focusWatcher.onChange = nil
            inAddressBar = false
            suppressMemory = false
        }
    }

    /// 传 nil 删除该 App 的显式规则，回到「按记忆走」。
    public func setRule(bundleID: String, sourceID: String?) {
        if let sourceID {
            settings.rules[bundleID] = sourceID
        } else {
            settings.rules.removeValue(forKey: bundleID)
        }
        persist()
    }

    public func rule(for bundleID: String) -> String? {
        settings.rules[bundleID]
    }

    /// 忽略某个 App：不套规则、不记记忆。取消忽略后原来的规则和记忆仍然有效。
    public func setIgnored(_ bundleID: String, _ ignored: Bool) {
        if ignored {
            settings.ignored.insert(bundleID)
        } else {
            settings.ignored.remove(bundleID)
        }
        persist()
    }

    public func isIgnored(_ bundleID: String) -> Bool {
        settings.ignored.contains(bundleID)
    }

    public func removeMemory(_ bundleID: String) {
        settings.memory.removeValue(forKey: bundleID)
        persist()
    }

    public func clearMemory() {
        settings.memory.removeAll()
        persist()
    }

    /// 切换延迟限制在 0–500ms：太短没意义，太长会让用户觉得输入法卡了。
    public func setSwitchDelay(_ milliseconds: Int) {
        settings.switchDelayMs = min(max(milliseconds, 0), 500)
        persist()
    }

    // MARK: - 失效的输入源

    /// 对一次账：哪些配着的源现在已经不可用了。
    ///
    /// 只在三个时刻跑：启动、系统发「输入法启停变了」通知、迁移之后。
    /// 不定时扫——换输入法是低频动作，为此常驻计时器不值当。
    ///
    /// `sources` 只为测试留口子；正常调用走 TIS 的实际列表。
    public func refreshSourceAvailability(_ sources: [InputSourceInfo]? = nil) {
        let list = sources ?? catalog.all
        // 读不到列表（无图形会话、TIS 异常）时保持原判：把整份配置误判成失效，
        // 会让用户一点「迁移」就全改成同一个源，比不提示糟糕得多
        guard !list.isEmpty else { return }

        installedIDs = Set(list.map(\.id))
        cacheSourceNames(list)
        recomputeMissing()
    }

    /// 迁移：把指向旧源的所有配置一次换成新源。
    ///
    /// 不做自动匹配——「搜狗拼音卸载了该换成谁」只有用户知道。这里只负责
    /// 在用户选好之后把四处引用（App 规则 / 记忆 / 地址栏 / 网站规则）改干净。
    @discardableResult
    public func migrateSource(from old: String, to new: String) -> MigrationSummary {
        guard old != new, installedIDs.contains(new) else { return .none }

        var apps = Set<String>()
        for (key, value) in settings.rules where value == old {
            settings.rules[key] = new
            apps.insert(key)
        }
        for (key, value) in settings.memory where value == old {
            settings.memory[key] = new
            apps.insert(key)
        }
        let addressBar = settings.addressBarSourceID == old
        if addressBar {
            settings.addressBarSourceID = new
        }
        var siteRules = 0
        for index in settings.siteRules.indices where settings.siteRules[index].sourceID == old {
            settings.siteRules[index].sourceID = new
            // 用户刚确认过这条配置还在乎，顺手刷新命中时间，界面上的「上次命中」跟着更新
            settings.siteRules[index].lastUsed = Date()
            siteRules += 1
        }

        let summary = MigrationSummary(apps: apps.count,
                                       siteRules: siteRules,
                                       addressBar: addressBar)
        guard !summary.isEmpty else { return .none }

        persist()
        refreshSourceAvailability()
        ActionLog.state("input.migrate", "\(old) -> \(new)：\(summary.total) 处")
        log.info("迁移输入法配置：\(old, privacy: .public) -> \(new, privacy: .public)，\(summary.total) 处")
        return summary
    }

    /// 把「这个源叫什么」存一份。系统卸载后查不到名字，失效提示就只能显示 ID。
    private func cacheSourceNames(_ sources: [InputSourceInfo]) {
        var names = settings.sourceNames
        for source in sources {
            names[source.id] = source.name
        }
        // 只留还在用的和配置里引用到的。否则换个输入法装十次，这份缓存会一直变长
        let referenced = referencedSourceIDs()
        let kept = names.filter { installedIDs.contains($0.key) || referenced.contains($0.key) }
        guard kept != settings.sourceNames else { return }
        settings.sourceNames = kept
        persist()
    }

    private func referencedSourceIDs() -> Set<String> {
        var ids = Set(settings.rules.values)
        ids.formUnion(settings.memory.values)
        ids.formUnion(settings.siteRules.map(\.sourceID))
        if let bar = settings.addressBarSourceID {
            ids.insert(bar)
        }
        return ids
    }

    private func recomputeMissing() {
        var appKeys: [String: Set<String>] = [:]
        for (key, value) in settings.rules where !installedIDs.contains(value) {
            appKeys[value, default: []].insert(key)
        }
        for (key, value) in settings.memory where !installedIDs.contains(value) {
            appKeys[value, default: []].insert(key)
        }

        var siteCounts: [String: Int] = [:]
        for rule in settings.siteRules where !installedIDs.contains(rule.sourceID) {
            siteCounts[rule.sourceID, default: 0] += 1
        }
        var bars = Set<String>()
        if let bar = settings.addressBarSourceID, !installedIDs.contains(bar) {
            bars.insert(bar)
        }

        let ids = Set(appKeys.keys)
            .union(siteCounts.keys)
            .union(bars)

        missingSources = ids.map { id in
            MissingSource(sourceID: id,
                          name: sourceName(id: id) ?? id,
                          appCount: appKeys[id]?.count ?? 0,
                          siteRuleCount: siteCounts[id] ?? 0,
                          addressBar: bars.contains(id))
        }.sorted {
            if $0.total != $1.total { return $0.total > $1.total }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - 事件处理

    private func handleFrontApp(_ app: FrontApp) {
        let key = app.bundleID ?? "pid:\(app.pid)"

        // 面板把 Baton 自己变成前台，不能因此记成「Baton 用的是这个源」
        if app.bundleID == Bundle.main.bundleIdentifier { return }

        // 通知中心、输入法候选、常驻后台的代理进程都会短暂「前台」，
        // 把它们记成记忆只会让列表变成一堆看不懂的条目，也没有切换的意义
        if let running = NSRunningApplication(processIdentifier: app.pid),
           running.activationPolicy != .regular {
            return
        }

        guard key != lastKey else { return }

        if let previous = lastKey,
           InputSourceResolver.shouldRemember(previous, settings: settings) {
            rememberCurrentSource(for: previous)
        }
        lastKey = key

        // 换了 App，地址栏 / 网站规则的状态作废；上一次还在等延迟的切换也作废
        inAddressBar = false
        suppressMemory = false
        lastFieldKey = nil
        pendingSwitch?.cancel()
        pendingSwitch = nil

        guard settings.enabled else { return }
        guard let target = InputSourceResolver.target(for: key, settings: settings) else { return }
        // 这个 App 配了输入框规则时，先把决定权让给焦点轮询：App 记忆和输入框规则
        // 常常是相反的两个源，先按记忆切一次、几十毫秒后再按规则切回来，中间那段
        // 时间打出来的字会落在错的源上，豆包这类输入法还会因为来回切而掉状态。
        // 等一轮焦点读不到（正文、读不到 AX）时，再在 160ms 后按 App 规则兜底。
        let hasFieldRules = settings.siteRules.contains {
            $0.app?.caseInsensitiveCompare(key) == .orderedSame
        }
        applyTarget(target, key: key, appName: app.name ?? key,
                    minimumDelayMs: hasFieldRules ? 160 : 0)
    }

    /// 「还在这块输入框里、但读不到文案」时要不要保持现状。
    ///
    /// 原生输入框的 placeholder 常常「有字就消失」：焦点没动，文案从「搜索」变成空，
    /// 这时候按「没命中规则」回退到 App 默认源，等于用户打第一个字就被弹回中文。
    ///
    /// 但换到另一个读不到文案的框（钉钉的聊天框就是这样，一个文案属性都没有）必须重新判断，
    /// 否则会带着上一个框定下的源进去；而上下文之后不再变化，也就再也没有机会切回来。
    /// 两种情况的区别只有元素身份，所以身份读不到时按老办法保守处理。
    static func keepsCurrentSource(context: BrowserContext,
                                   suppressMemory: Bool,
                                   lastFieldKey: String?) -> Bool {
        guard context.kind == .field, suppressMemory else { return false }
        guard context.label?.isEmpty ?? true else { return false }
        guard let key = context.fieldKey else { return true }
        return key == lastFieldKey
    }

    /// 焦点在网页正文、或根本读不到焦点时，不据此改源。
    ///
    /// Chrome 在输入框里打字、DOM 刷新、滚动时会短暂读不到焦点元素，轮询报一次
    /// page / unknown 就按 App 记忆切回默认源，紧接着回到输入框又切回来。
    /// 实测同一个输入框上 1 秒内来回切三次（2026-11-17 诊断日志）。
    /// 离开输入框本身不该是切源的理由 —— 真正换 App 由 handleFrontApp 负责。
    ///
    /// 地址栏里不走这条：进出地址栏是真实变化，且要保证记忆不被地址栏的源污染。
    static func keepsSourceOutsideField(_ context: BrowserContext, inAddressBar: Bool) -> Bool {
        guard !inAddressBar else { return false }
        return context.kind == .page || context.kind == .unknown
    }

    /// 焦点上下文变了：进/出地址栏、点到某个输入框、切到一个网站或 App。
    ///
    /// 只在「上下文变了」时动一次，不做持续强切：用户可能为了搜中文内容手动换回中文，
    /// 一直按回去就没法用了。
    private func handleFocusContext(_ context: BrowserContext, key: String) {
        // key 为空 = 前台已经不是要盯的 App，切源交给 handleFrontApp
        guard !key.isEmpty else {
            inAddressBar = false
            // 这里不能清 suppressMemory：切走 App 时 watcher 会先报一次「不是这个 App」，
            // 紧接着 handleFrontApp 才去记上一个 App 的记忆。提前清掉，网站规则定下的源
            // 就会被当成用户的习惯写进记忆（实测把 Chrome 的记忆写成了中文输入法）。
            return
        }

        let inBar = context.kind == .addressBar

        if Self.keepsSourceOutsideField(context, inAddressBar: inAddressBar) {
            // 网页正文 / 读不到焦点：不动源，也不动 inAddressBar / suppressMemory，
            // 免得切走 App 时把地址栏或网站规则定下的源写进记忆
            ActionLog.state("input.ctx.keep", "kind=\(context.kind) 不干预")
            return
        }

        if Self.keepsCurrentSource(context: context,
                                   suppressMemory: suppressMemory,
                                   lastFieldKey: lastFieldKey) {
            // 同一块框里文案消失（placeholder 打完字就不见了）时保持现状。
            // 记一笔，免得事后看不出「这次为什么没切」
            ActionLog.state("input.ctx.keep",
                            "kind=\(context.kind) field=\(String((context.fieldKey ?? "-").prefix(24)))")
            return
        }
        lastFieldKey = context.fieldKey

        // 有域名就是浏览器里的网页，按网站规则走（只看域名）；普通 App 没有域名，看 App 输入框规则
        let site = inBar
            ? nil
            : SiteRuleMatcher.match(host: context.host, rules: settings.siteRules)
        let appRule = site != nil
            ? nil
            : SiteRuleMatcher.match(app: key, label: context.label, rules: settings.siteRules)
        inAddressBar = inBar
        suppressMemory = inBar || site != nil || appRule != nil

        pendingSwitch?.cancel()
        pendingSwitch = nil

        guard settings.enabled else { return }
        guard let target = InputSourceResolver.target(for: key,
                                                      settings: settings,
                                                      inAddressBar: inBar,
                                                      host: context.host,
                                                      fieldLabel: context.label) else {
            return
        }
        ActionLog.state("input.ctx",
                        "kind=\(context.kind) host=\(context.host ?? "-") "
                        + "app=\(context.host == nil ? key : "-") "
                        + "label=\(String((context.label ?? "-").prefix(24))) "
                        + "target=\(target) suppress=\(suppressMemory)")
        if let hit = site ?? appRule, hit.sourceID == target {
            noteRuleHit(hit.id)
        }
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? key
        // 不等延迟：延迟是为了躲 App 激活时吞首字符，而这里是同一进程内的焦点移动，
        // 反着等只会让第一个字母先用旧源打出去
        applyTarget(target, key: key, appName: appName, respectsDelay: false)
    }

    /// 切到目标源，按设定的延迟执行。等待期间换 App / 用户自己换源就放弃。
    /// `minimumDelayMs` 是内部用的最小等待：给焦点轮询一个先出结果、取消这次切换的机会。
    private func applyTarget(_ target: String, key: String, appName: String,
                             respectsDelay: Bool = true, minimumDelayMs: Int = 0) {
        guard catalog.contains(id: target) else {
            log.info("规则指向的输入源不存在，跳过：\(target, privacy: .public)")
            return
        }
        guard target != catalog.currentID else { return }

        let delay = respectsDelay ? max(settings.switchDelayMs, minimumDelayMs) : 0
        guard delay > 0 else {
            select(target, appName: appName)
            return
        }

        pendingSwitch = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            } catch {
                return
            }
            guard let self, self.lastKey == key else { return }
            // 等待期间用户可能自己切了源，别把他改回去
            guard target != self.catalog.currentID else { return }
            self.select(target, appName: appName)
        }
    }

    private func select(_ target: String, appName: String, retrying: Bool = false) {
        // 通知分不清是谁换的源，先登记一下，紧接着到达的那条通知就不算用户意图
        lastSelfSwitchAt = Date()
        lastSelfTarget = target
        lastExternalOverrideAt = nil

        switchSerial &+= 1
        let serial = switchSerial
        let scene = sceneToken

        let before = catalog.currentID
        // CJKV 目标优先走进程级直接激活；提交了就不再走 TIS，避免两次切换互相打扰
        if !retrying, before != target, submitDirectActivation(target: target, appName: appName, scene: scene) {
            ActionLog.state("input.switch",
                            "\(before ?? "-") -> \(target) (\(appName)) via=direct")
        } else {
            let outcome = catalog.select(id: target)
            ActionLog.state("input.switch",
                            "\(outcome.before ?? "-") -> \(target) (\(appName)) "
                            + "status=\(outcome.status) now=\(outcome.after ?? "-") "
                            + "ok=\(outcome.changed)")
            if outcome.accepted {
                log.debug("切到 \(target, privacy: .public)（\(appName, privacy: .public)）")
            } else {
                log.error("切换输入源失败：\(target, privacy: .public) status=\(outcome.status)")
            }
            if !retrying, outcome.before != target {
                applyCJKVFix(target: target, appName: appName, serial: serial, scene: scene)
            }
        }
        settle(target: target, appName: appName, serial: serial,
               scene: scene, canRetry: !retrying)
    }

    /// 把输入源选择直接投给有键盘焦点的进程（CJKV 专用）。
    ///
    /// 返回 true 表示消息已提交，结果稍后由日志和 `settle` 对账；false 表示这条路不通，
    /// 调用方继续走 `TISSelectInputSource`。失败回退也在回调里做——那时场景可能已经变了，
    /// 所以只有还是同一个 App / 输入框时才补普通切换。
    @discardableResult
    private func submitDirectActivation(target: String, appName: String, scene: String) -> Bool {
        guard catalog.isCJKV(id: target),
              let source = catalog.tisSource(id: target) else { return false }
        switch PrivateInputSourceSelector.prepare(source) {
        case let .failure(error):
            ActionLog.state("input.switch.direct",
                            "prepare=\(error) target=\(target) (\(appName))")
            return false

        case let .success(request):
            ActionLog.state("input.switch.direct",
                            "submit target=\(target) pid=\(request.pid) (\(appName))")
            PrivateInputSourceSelector.select(request) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    ActionLog.state("input.switch.direct", "ok target=\(target) (\(appName))")
                case let .failure(error):
                    ActionLog.fail("input.switch.direct",
                                   "error=\(error) target=\(target) (\(appName))，回退普通切换")
                    guard self.settings.enabled, self.sceneToken == scene else { return }
                    self.select(target, appName: appName, retrying: true)
                }
            }
            return true
        }
    }

    /// 中文输入源的「图标切了、输入上下文没切」补救。
    ///
    /// `TISSelectInputSource` 对豆包这类组字输入源常常只改全局选中项：菜单栏已经是中文，
    /// 焦点里的输入框却仍按 ABC 处理，打出来还是英文字母；手动再切一次就好了。
    /// 这里照 Input Source Pro 的做法——先切到非 CJKV 源，再用系统自己的
    /// 「选择上一个输入法」快捷键切回目标，让输入上下文走一遍真正的切换流程。
    ///
    /// 只在可发事件（辅助功能已授权）且系统快捷键可用时做；否则维持原来的直接切换。
    private func applyCJKVFix(target: String, appName: String, serial: Int, scene: String) {
        guard catalog.isCJKV(id: target),
              let bounce = catalog.nonCJKVSourceID(), bounce != target,
              let shortcut = CJKVFix.previousInputSourceShortcut(),
              AXIsProcessTrusted() else {
            return
        }
        let bounced = catalog.select(id: bounce)
        // 先切走没成功就不要发快捷键：那会切到「上一个源」，不一定是目标
        guard bounced.after == bounce else { return }
        ActionLog.state("input.switch.fix", "bounce=\(bounce) target=\(target) (\(appName))")

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            // 期间换了 App / 输入框（或又有新的切换）就作废，别把快捷键发到别的场景
            guard let self, self.switchSerial == serial, self.sceneToken == scene else { return }
            ActionLog.state("input.switch.fix",
                            "shortcut target=\(target) from=\(self.catalog.currentID ?? "-") (\(appName))")
            CJKVFix.post(shortcut)
        }
    }

    /// 触发这次切换的场景快照：换了 App、换了输入框、进出地址栏都算场景变了。
    /// 对账时「源变了」是弹回还是场景该变，靠它区分。
    private var sceneToken: String {
        "\(lastKey ?? "-")|\(lastFieldKey ?? "-")|\(inAddressBar)"
    }

    /// 切换没落位时要不要补切一次。
    ///
    /// 补切只针对「系统 / 第三方输入法把源弹回」：几十毫秒内被改回去，用户来不及动手。
    /// 场景已经变了（换 App、换输入框）或用户自己换过源，都不该抢回来。
    /// `internal` 是为了直接测判定条件，不用真的去动系统输入源。
    static func shouldRetry(after observed: String?,
                            target: String,
                            scene: String,
                            currentScene: String,
                            enabled: Bool,
                            userOverride: Bool) -> Bool {
        guard enabled, observed != target, scene == currentScene else { return false }
        return !userOverride
    }

    /// 用户是不是在我们切完之后自己动过手。切换后 200ms 以内的改动算系统弹回，
    /// 更慢的多半是用户按了 ⌃Space。
    private var userOverrideSinceLastSwitch: Bool {
        guard let changed = lastExternalOverrideAt, let switched = lastSelfSwitchAt else { return false }
        return changed.timeIntervalSince(switched) > 0.2
    }

    /// 切换后隔一会再对一次账。
    ///
    /// 豆包这类第三方输入法不是同步接管的：`TISSelectInputSource` 返回 noErr 时
    /// 系统可能还停在旧源上，过一两百毫秒才生效。只有把「切完立刻读」和
    /// 「等一会再读」分开记，才能分清是「请求被吞了」还是「切过去又被弹回来」。
    private func settle(target: String, appName: String, serial: Int,
                        scene: String, canRetry: Bool) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            // 这期间又切了一次源：两次回读都不算数，等新的那次自己报
            guard let self, self.switchSerial == serial else { return }
            let first = self.catalog.currentID
            if first != target {
                ActionLog.fail("input.switch.unsettled",
                               "target=\(target) after250ms=\(first ?? "-") app=\(appName)")
                // 被弹回了。场景没变、用户也没自己换源，就补切一次——
                // 用户此刻正等着打字，不补的话就是「明明切了还是英文」。
                // 只补一次，补完再失败就只记日志，免得和输入法对着抢。
                if self.catalog.contains(id: target),
                   Self.shouldRetry(after: first, target: target,
                                    scene: scene, currentScene: self.sceneToken,
                                    enabled: self.settings.enabled,
                                    userOverride: self.userOverrideSinceLastSwitch) {
                    ActionLog.state("input.switch.retry",
                                    "target=\(target) from=\(first ?? "-") app=\(appName)")
                    self.select(target, appName: appName, retrying: true)
                }
                return
            }
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard self.switchSerial == serial else { return }
            let second = self.catalog.currentID
            if second != target {
                // 一秒后才被弹回，多半是用户已经换到别的场景动手了，不补切
                ActionLog.fail("input.switch.reverted",
                               "target=\(target) after1s=\(second ?? "-") app=\(appName)")
            }
        }
    }

    /// 换源通知：可能是用户按了 ⌃Space 或点菜单，也可能是 Baton 自己刚切的。
    ///
    /// 只按时间去重、不看当前源：`TISSelectInputSource` 的通知有可能早于当前源生效，
    /// 那时拿 `currentID` 比会认成「用户切了」，把切换前的旧源写进 App 记忆。
    private func handleSelectedSourceChanged() {
        if let lastSelfSwitchAt, Date().timeIntervalSince(lastSelfSwitchAt) < 0.6 {
            // 我们自己刚切的，不算用户意图；记一笔是为了确认通知确实到了、
            // 以及通知到达那一刻系统认为的当前源是什么（排查「切了却没生效」用）。
            // expected / since 一起记：current 和 expected 不一致，就说明这次通知
            // 不是对我们那次切换的回执，而是别人把源改掉了；since 用来分清是系统弹回还是用户自己切
            let current = catalog.currentID
            let since = Int(Date().timeIntervalSince(lastSelfSwitchAt) * 1000)
            ActionLog.state("input.notify.self",
                            "current=\(current ?? "-") expected=\(lastSelfTarget ?? "-") since=\(since)ms")
            if let expected = lastSelfTarget, current != expected {
                lastExternalOverrideAt = Date()
            }
            return
        }
        // 到这里就是我们自己没切、却变了源：用户按了 ⌃Space / 点菜单，
        // 或者第三方输入法自己改了状态。排查「怎么又变英文了」时这条最有用
        ActionLog.state("input.notify", "current=\(catalog.currentID ?? "-")")
        rememberCurrentSource()
    }

    private func rememberCurrentSource() {
        guard let key = lastKey else { return }
        rememberCurrentSource(for: key)
    }

    private func rememberCurrentSource(for key: String) {
        guard InputSourceResolver.shouldRemember(key, settings: settings) else { return }
        // 地址栏里用的是「敲网址的源」，网页规则里用的是「这个网站的源」，
        // 都不是这个 App 的习惯，记进去会把记忆搞脏
        guard !inAddressBar, !suppressMemory else { return }
        guard let current = catalog.currentID else { return }
        guard settings.memory[key] != current else { return }
        settings.memory[key] = current
        ActionLog.state("input.memory", "\(key)=\(current)")
        persist()
    }

    private func persist() {
        do {
            try store.save(settings)
        } catch {
            log.error("输入法设置保存失败：\(String(describing: error), privacy: .public)")
        }
    }

    private static func key(for app: NSRunningApplication?) -> String? {
        guard let app else { return nil }
        if let bundleID = app.bundleIdentifier { return bundleID }
        return "pid:\(app.processIdentifier)"
    }
}
