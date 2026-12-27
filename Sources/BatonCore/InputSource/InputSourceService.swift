import AppKit
import Carbon
import os

/// 按前台 App / 网站自动切换输入法。
///
/// 真正的决策与执行都在 v2 链路里：
/// - `InputSourceTriggers` 收系统事件
/// - `InputSourceReconciler` 维护状态、算目标
/// - `InputSourceSwitcher` 落成 TIS 调用（含 CJKV 修复）
///
/// 这一层只负责配置读写、持久化和给 UI 的 facade。旧版的焦点轮询、
/// 延迟切换、App 输入框规则、私有进程激活都已删除。
@MainActor
public final class InputSourceService {
    public private(set) var configuration: InputSourceConfiguration

    private let hub: EventHub
    private let store: InputSourceStore
    private let catalog: InputSourceCatalog
    private let log = Logger(subsystem: "com.selier.baton", category: "inputsource")

    private var started = false
    /// 输入法启用/停用列表变了（装了新输入法、卸载旧的）
    private var availabilityObserver: NSObjectProtocol?
    /// 当前系统里能选、已启用的源 ID。缓存起来，UI 每次刷新不必重新问 TIS
    private var installedIDs: Set<String> = []
    /// 上一次把「规则命中时间」写盘的时刻。命中可能很频繁，按小时节流
    private var lastHitPersistAt: Date?

    /// 配置里引用了、但系统里现在找不到的源。换输入法后旧配置会落到这里
    public private(set) var missingSources: [MissingSource] = []

    private lazy var switcher = InputSourceSwitcher(
        configuration: { [unowned self] in self.configuration }
    )

    private lazy var reconciler = InputSourceReconciler(dependencies: .init(
        readActual: { [weak self] in self?.switcher.reconciliationSource() },
        rule: { [weak self] context in
            guard let self else { return nil }
            return InputSourcePolicy.resolve(context, configuration: self.configuration)
        },
        select: { [weak self] target, context in
            self?.switcher.switchTo(target, context: context)
        },
        cache: { [weak self] context, source in
            self?.cache(context, source)
        }
    ))

    private lazy var triggers = InputSourceTriggers(
        hub: hub,
        reconciler: reconciler,
        configuration: { [unowned self] in self.configuration },
        readSource: { [weak self] in self?.switcher.reconciliationSource() }
    )

    public init(hub: EventHub, directory: URL? = nil) throws {
        let catalog = InputSourceCatalog()
        self.hub = hub
        self.store = try InputSourceStore(directory: directory)
        self.catalog = catalog
        self.configuration = Self.loadConfiguration(store: store, catalog: catalog)
        refreshSourceAvailability()
        reconciler.onSnapshot = { [weak self] snapshot in
            self?.handleSnapshot(snapshot)
        }
    }

    private static func loadConfiguration(store: InputSourceStore,
                                         catalog: InputSourceCatalog) -> InputSourceConfiguration {
        if let current = store.loadCurrent() {
            return current
        }
        if let legacy = store.loadLegacy() {
            var dropped = 0
            let migrated = InputSourceConfiguration(legacy: legacy,
                                                     defaultSourceID: latinDefaultSourceID(catalog),
                                                     droppedFieldRuleCount: &dropped)
            try? store.backupLegacyFile()
            try? store.save(migrated)
            ActionLog.state("input.migrate.config",
                            "v1→v2 apps=\(migrated.apps.count) sites=\(migrated.browserRules.count) "
                            + "memory=\(migrated.memory.count) droppedFieldRules=\(dropped)")
            return migrated
        }
        return InputSourceConfiguration(defaultSourceID: latinDefaultSourceID(catalog))
    }

    /// 迁移时不能拿「当前的源」当默认，否则正用着中文输入法会被固化成全局默认。
    private static func latinDefaultSourceID(_ catalog: InputSourceCatalog) -> String? {
        let all = catalog.all
        if all.contains(where: { $0.id == "com.apple.keylayout.ABC" }) {
            return "com.apple.keylayout.ABC"
        }
        return all.first(where: { $0.isASCIICapable })?.id
    }

    // MARK: - 只读 facade

    public var isEnabled: Bool { configuration.enabled }
    public var currentSourceID: String? { catalog.currentID }
    public var currentSourceName: String? { catalog.currentName }
    public var installedSources: [InputSourceInfo] { catalog.all }
    public var defaultSourceID: String? { configuration.defaultSourceID }
    public var restorePreviouslyUsed: Bool { configuration.restorePreviouslyUsed }
    public var addressBarSourceID: String? { configuration.addressBarSourceID }
    public var spotlightSourceID: String? { configuration.floatingApps["com.apple.Spotlight"] }
    public var ignoredApps: Set<String> { configuration.ignored }
    public var browserRules: [InputSourceBrowserRule] { configuration.browserRules }

    /// App 规则（bundle id → 强制源）。没有强制源的 App 规则不出现在这里。
    public var rules: [String: String] {
        configuration.apps.compactMapValues { rule in
            guard let id = rule.forcedSourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else { return nil }
            return id
        }
    }

    /// App 记忆。缓存里还有网站级条目，界面按 App 展示时只取 `app:` 前缀。
    public var memory: [String: String] {
        Dictionary(uniqueKeysWithValues: configuration.memory.compactMap { key, value in
            key.hasPrefix("app:") ? (String(key.dropFirst(4)), value) : nil
        })
    }

    /// 全部缓存条目（App + 网站）。「清除记忆」按这个数说。
    public var memoryCount: Int { configuration.memory.count }

    public func sourceName(id: String) -> String? {
        // 先查缓存：源被卸载后 TIS 里已经没有了，但配置里还引用着，得能说出它叫什么
        configuration.sourceNames[id] ?? installedSources.first { $0.id == id }?.name
    }

    public func isSourceAvailable(_ id: String) -> Bool {
        installedIDs.contains(id)
    }

    public func rule(for bundleID: String) -> String? {
        guard let id = configuration.apps[bundleID]?.forcedSourceID?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else { return nil }
        return id
    }

    public func isIgnored(_ bundleID: String) -> Bool {
        configuration.ignored.contains(bundleID)
    }

    /// 这条网站规则最近一次命中是什么时候。nil = 从没命中过（重启后仍保留，不归零）。
    public func lastHit(ruleID: String) -> Date? {
        configuration.browserRules.first { $0.id == ruleID }?.lastUsed
    }

    // MARK: - 生命周期

    public func start() {
        guard !started else { return }
        started = true

        triggers.suppressesOwnActivation = { [weak self] in
            self?.switcher.suppressesSelfActivation ?? false
        }
        triggers.start()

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

        log.info("输入法自动切换已启用：App 规则 \(self.configuration.apps.count) 条，网站规则 \(self.configuration.browserRules.count) 条，记忆 \(self.configuration.memory.count) 条")
    }

    public func stop() {
        guard started else { return }
        started = false
        triggers.stop()
        switcher.cancelPendingWork()
        if let availabilityObserver {
            DistributedNotificationCenter.default().removeObserver(availabilityObserver)
        }
        availabilityObserver = nil
    }

    // MARK: - 对外操作

    public func setEnabled(_ enabled: Bool) {
        guard configuration.enabled != enabled else { return }
        configuration.enabled = enabled
        persist()
        notifyRulesChanged()
    }

    /// 导入配置时整份替换。
    public func replaceConfiguration(_ new: InputSourceConfiguration) {
        configuration = new
        configuration.version = InputSourceConfiguration.currentVersion
        // 旧配置包迁过来时没有默认源；不补一个，切到任何 App 都只剩规则/记忆可依
        if configuration.defaultSourceID == nil {
            configuration.defaultSourceID = Self.latinDefaultSourceID(catalog)
        }
        refreshSourceAvailability()
        persist()
        notifyRulesChanged()
    }

    /// 全局「恢复上次使用的输入法」策略。关掉后每次进 App 都切回规则/默认源。
    public func setRestorePreviouslyUsed(_ enabled: Bool) {
        guard configuration.restorePreviouslyUsed != enabled else { return }
        configuration.restorePreviouslyUsed = enabled
        persist()
        notifyRulesChanged()
    }

    /// 传 nil 关掉地址栏规则。
    public func setAddressBarSource(_ sourceID: String?) {
        let normalized = sourceID?.isEmpty == true ? nil : sourceID
        guard configuration.addressBarSourceID != normalized else { return }
        configuration.addressBarSourceID = normalized
        persist()
        notifyRulesChanged()
    }

    /// 传 nil 关掉 Spotlight 面板规则。
    public func setSpotlightSource(_ sourceID: String?) {
        let normalized = sourceID?.isEmpty == true ? nil : sourceID
        guard configuration.floatingApps["com.apple.Spotlight"] != normalized else { return }
        configuration.floatingApps["com.apple.Spotlight"] = normalized
        persist()
        notifyRulesChanged()
    }

    /// 传 nil 删除该 App 的强制源，回到「按记忆走」。
    public func setRule(bundleID: String, sourceID: String?) {
        let normalized = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasForcedSource = !(normalized ?? "").isEmpty
        if hasForcedSource {
            var rule = configuration.apps[bundleID] ?? InputSourceAppRule()
            rule.forcedSourceID = normalized
            configuration.apps[bundleID] = rule
        } else if var rule = configuration.apps[bundleID] {
            rule.forcedSourceID = nil
            // 只剩继承语义时整条删掉，配置文件不留空壳
            if rule.restore == .inherit && !rule.hideIndicator {
                configuration.apps.removeValue(forKey: bundleID)
            } else {
                configuration.apps[bundleID] = rule
            }
        }
        persist()
        notifyRulesChanged()
    }

    /// 忽略某个 App：不套规则、不记记忆。取消忽略后原来的规则和记忆仍然有效。
    public func setIgnored(_ bundleID: String, _ ignored: Bool) {
        guard configuration.ignored.contains(bundleID) != ignored else { return }
        if ignored {
            configuration.ignored.insert(bundleID)
        } else {
            configuration.ignored.remove(bundleID)
        }
        persist()
        notifyRulesChanged()
    }

    public func removeMemory(_ bundleID: String) {
        guard configuration.memory.removeValue(forKey: "app:" + bundleID) != nil else { return }
        persist()
    }

    public func clearMemory() {
        guard !configuration.memory.isEmpty else { return }
        configuration.memory.removeAll()
        persist()
    }

    /// 权限或输入法列表变化后重挂监听。设置页打开时调一次，
    /// 用户刚在系统设置里授完「辅助功能」不用重启 Baton。
    public func refreshWatchers() {
        notifyRulesChanged()
    }

    // MARK: - 网站规则

    /// 网站规则一个「类型 + 值」一条，重复添加等于改源。
    public func addBrowserRule(_ rule: InputSourceBrowserRule) {
        var normalized = rule
        let value = normalized.value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalized.type {
        case .domainSuffix, .domain:
            guard let host = InputSourceHostNormalizer.normalize(value) else { return }
            normalized.value = host
        case .urlRegex:
            guard !value.isEmpty else { return }
            normalized.value = value
        }
        guard !normalized.sourceID.isEmpty else { return }

        if let index = configuration.browserRules.firstIndex(where: { $0.id == normalized.id }) {
            configuration.browserRules[index] = normalized
        } else {
            configuration.browserRules.append(normalized)
        }
        persist()
        notifyRulesChanged()
    }

    public func removeBrowserRule(id: String) {
        let before = configuration.browserRules.count
        configuration.browserRules.removeAll { $0.id == id }
        guard configuration.browserRules.count != before else { return }
        persist()
        notifyRulesChanged()
    }

    public func setBrowserRuleSource(id: String, sourceID: String) {
        guard let index = configuration.browserRules.firstIndex(where: { $0.id == id }) else { return }
        guard configuration.browserRules[index].sourceID != sourceID else { return }
        configuration.browserRules[index].sourceID = sourceID
        persist()
        notifyRulesChanged()
    }

    /// 记一次命中。写盘按小时节流：每进一次网站就可能命中一次，
    /// 次次落盘没必要，设置页显示到分钟级就够用了。
    /// `internal` + `now` 参数是为了让测试能验证节流。
    func noteRuleHit(_ id: String, now: Date = Date()) {
        guard let index = configuration.browserRules.firstIndex(where: { $0.id == id }) else { return }
        configuration.browserRules[index].lastUsed = now
        if let lastHitPersistAt, now.timeIntervalSince(lastHitPersistAt) < 3600 { return }
        lastHitPersistAt = now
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
    /// 在用户选好之后把引用改干净。
    @discardableResult
    public func migrateSource(from old: String, to new: String) -> MigrationSummary {
        guard old != new, installedIDs.contains(new) else { return .none }

        var apps = Set<String>()
        for (bundleID, var rule) in configuration.apps where rule.forcedSourceID == old {
            rule.forcedSourceID = new
            configuration.apps[bundleID] = rule
            apps.insert(bundleID)
        }
        for (key, value) in configuration.memory where value == old {
            configuration.memory[key] = new
            if key.hasPrefix("app:") {
                apps.insert(String(key.dropFirst(4)))
            }
        }
        let addressBar = configuration.addressBarSourceID == old
        if addressBar {
            configuration.addressBarSourceID = new
        }
        var floating = false
        for (bundleID, value) in configuration.floatingApps where value == old {
            configuration.floatingApps[bundleID] = new
            floating = true
        }
        var siteRules = 0
        for index in configuration.browserRules.indices where configuration.browserRules[index].sourceID == old {
            configuration.browserRules[index].sourceID = new
            // 用户刚确认过这条配置还在乎，顺手刷新命中时间，界面上的「上次命中」跟着更新
            configuration.browserRules[index].lastUsed = Date()
            siteRules += 1
        }
        if configuration.defaultSourceID == old {
            configuration.defaultSourceID = new
        }

        let summary = MigrationSummary(apps: apps.count,
                                       siteRules: siteRules,
                                       addressBar: addressBar,
                                       spotlight: floating)
        guard !summary.isEmpty else { return .none }

        persist()
        refreshSourceAvailability()
        notifyRulesChanged()
        ActionLog.state("input.migrate", "\(old) -> \(new)：\(summary.total) 处")
        log.info("迁移输入法配置：\(old, privacy: .public) -> \(new, privacy: .public)，\(summary.total) 处")
        return summary
    }

    /// 把「这个源叫什么」存一份。系统卸载后查不到名字，失效提示就只能显示 ID。
    private func cacheSourceNames(_ sources: [InputSourceInfo]) {
        var names = configuration.sourceNames
        for source in sources {
            names[source.id] = source.name
        }
        // 只留还在用的和配置里引用到的。否则换个输入法装十次，这份缓存会一直变长
        let referenced = referencedSourceIDs()
        let kept = names.filter { installedIDs.contains($0.key) || referenced.contains($0.key) }
        guard kept != configuration.sourceNames else { return }
        configuration.sourceNames = kept
        persist()
    }

    private func referencedSourceIDs() -> Set<String> {
        var ids = Set(configuration.apps.values.compactMap { $0.forcedSourceID })
        ids.formUnion(configuration.memory.values)
        ids.formUnion(configuration.browserRules.map(\.sourceID))
        ids.formUnion(configuration.floatingApps.values)
        if let bar = configuration.addressBarSourceID {
            ids.insert(bar)
        }
        if let fallback = configuration.defaultSourceID {
            ids.insert(fallback)
        }
        return ids
    }

    private func recomputeMissing() {
        var appKeys: [String: Set<String>] = [:]
        for (bundleID, rule) in configuration.apps {
            guard let id = rule.forcedSourceID, !id.isEmpty,
                  !installedIDs.contains(id) else { continue }
            appKeys[id, default: []].insert(bundleID)
        }
        for (key, value) in configuration.memory where !installedIDs.contains(value) {
            guard key.hasPrefix("app:") else { continue }
            appKeys[value, default: []].insert(String(key.dropFirst(4)))
        }

        var siteCounts: [String: Int] = [:]
        for rule in configuration.browserRules where !installedIDs.contains(rule.sourceID) {
            siteCounts[rule.sourceID, default: 0] += 1
        }
        var bars = Set<String>()
        if let bar = configuration.addressBarSourceID, !installedIDs.contains(bar) {
            bars.insert(bar)
        }
        var spotlights = Set<String>()
        for (bundleID, sourceID) in configuration.floatingApps where !installedIDs.contains(sourceID) {
            if bundleID == "com.apple.Spotlight" {
                spotlights.insert(sourceID)
            } else {
                appKeys[sourceID, default: []].insert(bundleID)
            }
        }
        var defaults = Set<String>()
        if let fallback = configuration.defaultSourceID, !installedIDs.contains(fallback) {
            defaults.insert(fallback)
        }

        let ids = Set(appKeys.keys)
            .union(siteCounts.keys)
            .union(bars)
            .union(spotlights)
            .union(defaults)

        missingSources = ids.map { id in
            MissingSource(sourceID: id,
                          name: sourceName(id: id) ?? id,
                          appCount: appKeys[id]?.count ?? 0,
                          siteRuleCount: siteCounts[id] ?? 0,
                          addressBar: bars.contains(id),
                          spotlight: spotlights.contains(id),
                          defaultSource: defaults.contains(id))
        }.sorted {
            if $0.total != $1.total { return $0.total > $1.total }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - 内部

    /// 唯一缓存写入口。只在策略允许且当前源不是基线源时写；否则清掉旧条目。
    private func cache(_ context: InputSourceContext, _ source: InputSourceID) {
        // 关掉自动切换后，用户在当前 App 里手动换的源不代表习惯；
        // 更不能把已有记忆当成「不需要恢复」顺手删掉
        guard configuration.enabled, let key = context.cacheKey else { return }
        let persistentID = source.persistentID
        if InputSourcePolicy.shouldCache(context, source: source, configuration: configuration) {
            guard configuration.memory[key] != persistentID else { return }
            configuration.memory[key] = persistentID
            persist()
            ActionLog.state("input.memory", "\(key)=\(persistentID)")
        } else if configuration.memory.removeValue(forKey: key) != nil {
            persist()
            ActionLog.state("input.memory", "clear \(key)")
        }
    }

    private func handleSnapshot(_ snapshot: InputSourceSnapshot) {
        guard let context = snapshot.context,
              case .browser(_, let host, let url, let isAddressBar) = context,
              !isAddressBar,
              let rule = InputSourcePolicy.matchBrowserRule(
                  host: host, url: url, rules: configuration.browserRules
              ) else { return }
        switch snapshot.reason {
        case .resolution(.browserRule):
            noteRuleHit(rule.id)
        case .noChanges where rule.sourceID == snapshot.source.persistentID:
            // 进来时已经是规则指定的源：也算这条规则命中过
            noteRuleHit(rule.id)
        default:
            break
        }
    }

    private func notifyRulesChanged() {
        guard started else { return }
        triggers.rulesChanged()
    }

    private func persist() {
        do {
            try store.save(configuration)
        } catch {
            log.error("输入法设置保存失败：\(String(describing: error), privacy: .public)")
        }
    }
}
