import XCTest
@testable import BatonCore

final class InputSourceResolverTests: XCTestCase {
    func testRuleWinsOverMemory() {
        let settings = InputSourceSettings(
            rules: ["com.apple.Terminal": "com.apple.keylayout.ABC"],
            memory: ["com.apple.Terminal": "com.apple.inputmethod.SCIM.ITABC"]
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.apple.Terminal", settings: settings),
            "com.apple.keylayout.ABC"
        )
    }

    func testFallsBackToMemory() {
        let settings = InputSourceSettings(memory: ["com.tencent.xinWeChat": "com.apple.inputmethod.SCIM.ITABC"])
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.tencent.xinWeChat", settings: settings),
            "com.apple.inputmethod.SCIM.ITABC"
        )
    }

    func testNoRuleNoMemoryMeansHandsOff() {
        XCTAssertNil(InputSourceResolver.target(for: "com.foo.bar", settings: InputSourceSettings()))
    }

    func testEmptyRuleIsTreatedAsUnset() {
        let settings = InputSourceSettings(
            rules: ["com.foo.bar": ""],
            memory: ["com.foo.bar": "com.apple.keylayout.ABC"]
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.foo.bar", settings: settings),
            "com.apple.keylayout.ABC"
        )
    }

    /// 忽略是最高优先级：连显式规则都不生效，否则用户勾了「忽略」还会被切走。
    func testIgnoredWinsOverRuleAndMemory() {
        let settings = InputSourceSettings(
            rules: ["com.apple.Terminal": "com.apple.keylayout.ABC"],
            memory: ["com.apple.Terminal": "com.apple.inputmethod.SCIM.ITABC"],
            ignored: ["com.apple.Terminal"]
        )
        XCTAssertNil(InputSourceResolver.target(for: "com.apple.Terminal", settings: settings))
        XCTAssertFalse(InputSourceResolver.shouldRemember("com.apple.Terminal", settings: settings))
    }

    func testOtherAppsStillWorkWhenOneIsIgnored() {
        let settings = InputSourceSettings(
            memory: ["com.apple.Terminal": "com.apple.keylayout.ABC"],
            ignored: ["com.jetbrains.intellij"]
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.apple.Terminal", settings: settings),
            "com.apple.keylayout.ABC"
        )
        XCTAssertTrue(InputSourceResolver.shouldRemember("com.apple.Terminal", settings: settings))
    }

    /// 地址栏比「这个 App 用什么」更具体：在 Chrome 里敲网址和在 Chrome 里写文档，期望的源不同。
    func testAddressBarWinsOverAppRule() {
        let settings = InputSourceSettings(
            rules: ["com.google.Chrome": "com.apple.inputmethod.SCIM.ITABC"],
            addressBarSourceID: "com.apple.keylayout.ABC"
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.google.Chrome", settings: settings, inAddressBar: true),
            "com.apple.keylayout.ABC"
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.google.Chrome", settings: settings, inAddressBar: false),
            "com.apple.inputmethod.SCIM.ITABC"
        )
    }

    func testAddressBarUnsetFallsBackToAppRule() {
        let settings = InputSourceSettings(rules: ["com.google.Chrome": "com.apple.inputmethod.SCIM.ITABC"])
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.google.Chrome", settings: settings, inAddressBar: true),
            "com.apple.inputmethod.SCIM.ITABC"
        )
    }

    /// 勾了忽略的 App 连地址栏都不该碰：用户说过「完全不管这个 App」。
    func testIgnoredBeatsAddressBar() {
        let settings = InputSourceSettings(
            ignored: ["com.google.Chrome"],
            addressBarSourceID: "com.apple.keylayout.ABC"
        )
        XCTAssertNil(InputSourceResolver.target(for: "com.google.Chrome",
                                                settings: settings,
                                                inAddressBar: true))
    }

    /// 网站规则比 App 规则具体：GitHub 里写中文，不该被整站英文的设定推翻。
    /// 按链接级别生效，同一站点所有输入框都用这一个源。
    func testSiteRuleWinsOverAppRule() {
        let settings = InputSourceSettings(
            rules: ["com.google.Chrome": "com.apple.keylayout.ABC"],
            siteRules: [SiteRule(host: "github.com", sourceID: "pinyin")]
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.google.Chrome",
                                       settings: settings,
                                       host: "github.com",
                                       fieldLabel: "写评论…"),
            "pinyin"
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.google.Chrome",
                                       settings: settings,
                                       host: "github.com",
                                       fieldLabel: "Search"),
            "pinyin"
        )
    }

    /// 地址栏优先于网站规则：敲网址永远是 ASCII 动作。
    func testAddressBarBeatsSiteRule() {
        let settings = InputSourceSettings(
            addressBarSourceID: "com.apple.keylayout.ABC",
            siteRules: [SiteRule(host: "github.com", sourceID: "pinyin")]
        )
        XCTAssertEqual(
            InputSourceResolver.target(for: "com.google.Chrome",
                                       settings: settings,
                                       inAddressBar: true,
                                       host: "github.com"),
            "com.apple.keylayout.ABC"
        )
    }

    func testIgnoredBeatsSiteRule() {
        let settings = InputSourceSettings(
            ignored: ["com.google.Chrome"],
            siteRules: [SiteRule(host: "github.com", sourceID: "pinyin")]
        )
        XCTAssertNil(InputSourceResolver.target(for: "com.google.Chrome",
                                                settings: settings,
                                                host: "github.com"))
    }
}

/// 设置页列表的排序：已配置的必须永远在最上面，否则 App 一多又要往下翻。
final class InputSourceRowOrderTests: XCTestCase {
    private func row(_ name: String,
                     rule: String? = nil,
                     ignored: Bool = false,
                     memory: String? = nil,
                     running: Bool = false) -> InputSourceRowModel {
        InputSourceRowModel(bundleID: "id.\(name)",
                            name: name,
                            ruleSourceID: rule,
                            isIgnored: ignored,
                            memorySourceID: memory,
                            isRunning: running)
    }

    func testConfiguredFirstThenRunningThenMemoryThenName() {
        let rows = [
            row("Zebra"),                       // 什么都没有
            row("WeChat", memory: "scim"),      // 记住过
            row("Xcode", running: true),        // 正在运行
            row("Terminal", rule: "abc"),       // 显式规则
            row("IntelliJ", ignored: true),     // 忽略也算配置过
            row("Alpha"),
        ]
        XCTAssertEqual(
            InputSourceRowModel.ordered(rows).map(\.name),
            ["IntelliJ", "Terminal", "Xcode", "WeChat", "Alpha", "Zebra"]
        )
    }

    func testManagedFilterExcludesUntouchedApps() {
        XCTAssertTrue(row("A", rule: "abc").isManaged)
        XCTAssertTrue(row("B", ignored: true).isManaged)
        XCTAssertTrue(row("C", memory: "scim").isManaged)
        XCTAssertTrue(row("D", running: true).isManaged)
        XCTAssertFalse(row("E").isManaged)
    }
}

/// 网站规则的匹配逻辑：域名收敛、子域、关键字优先级。
final class SiteRuleMatcherTests: XCTestCase {
    func testNormalizeHostFromAddressBarValue() {
        // 地址栏给的就是这种：没有 scheme，带端口和路径
        XCTAssertEqual(SiteRuleMatcher.normalizeHost("dev-box.example.com:8443/session/abc"),
                       "dev-box.example.com")
        XCTAssertEqual(SiteRuleMatcher.normalizeHost("https://GitHub.com/selierlin/baton"),
                       "github.com")
        XCTAssertEqual(SiteRuleMatcher.normalizeHost("www.google.com"), "google.com")
        XCTAssertEqual(SiteRuleMatcher.normalizeHost("  localhost:3000  "), "localhost")
        XCTAssertNil(SiteRuleMatcher.normalizeHost(""))
        XCTAssertNil(SiteRuleMatcher.normalizeHost(nil))
    }

    func testSubdomainMatches() {
        XCTAssertTrue(SiteRuleMatcher.hostMatches("gist.github.com", ruleHost: "github.com"))
        XCTAssertTrue(SiteRuleMatcher.hostMatches("github.com", ruleHost: "github.com"))
        // 别把 notgithub.com 当成 github.com
        XCTAssertFalse(SiteRuleMatcher.hostMatches("notgithub.com", ruleHost: "github.com"))
    }

    /// 网站规则只按域名生效：旧数据里带关键字的行也不再按输入框区分
    func testSiteRuleIgnoresKeyword() {
        let rules = [
            SiteRule(host: "github.com", keyword: "写评论", sourceID: "pinyin"),
            SiteRule(host: "github.com", sourceID: "abc"),
        ]
        XCTAssertEqual(SiteRuleMatcher.match(host: "github.com", rules: rules)?.sourceID, "pinyin")
    }

    func testLongerHostWins() {
        let rules = [
            SiteRule(host: "google.com", sourceID: "abc"),
            SiteRule(host: "docs.google.com", sourceID: "pinyin"),
        ]
        XCTAssertEqual(SiteRuleMatcher.match(host: "docs.google.com", rules: rules)?.sourceID, "pinyin")
    }

    func testNoHostNoMatch() {
        let rules = [SiteRule(host: "github.com", sourceID: "abc")]
        XCTAssertNil(SiteRuleMatcher.match(host: nil, rules: rules))
    }
}

/// 老版本的 input-source.json 只有三个键，升级后不能因为缺字段就退回默认配置。
final class InputSourceDecodingTests: XCTestCase {
    func testDecodesLegacyJSON() throws {
        let json = """
        {"enabled":false,"rules":{"a":"b"},"memory":{"c":"d"}}
        """
        let settings = try JSONDecoder().decode(InputSourceSettings.self, from: Data(json.utf8))
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.rules["a"], "b")
        XCTAssertEqual(settings.memory["c"], "d")
        XCTAssertTrue(settings.ignored.isEmpty)
        XCTAssertEqual(settings.switchDelayMs, 0)
    }

    func testRoundTripKeepsNewFields() throws {
        var settings = InputSourceSettings()
        settings.ignored = ["com.apple.Terminal", "com.jetbrains.intellij"]
        settings.switchDelayMs = 100
        settings.addressBarSourceID = "com.apple.keylayout.ABC"
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(InputSourceSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
    }

    /// 没配地址栏就不要往 JSON 里写 null，配置文件要能一眼看懂。
    func testUnsetAddressBarIsOmitted() throws {
        let data = try JSONEncoder().encode(InputSourceSettings())
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("addressBarSourceID"))
        XCTAssertNil(try JSONDecoder().decode(InputSourceSettings.self, from: data).addressBarSourceID)
    }

    func testLegacyJSONHasNoSiteRules() throws {
        let json = """
        {"enabled":true,"rules":{},"memory":{},"addressBarSourceID":"com.apple.keylayout.ABC"}
        """
        let settings = try JSONDecoder().decode(InputSourceSettings.self, from: Data(json.utf8))
        XCTAssertTrue(settings.siteRules.isEmpty)
    }

    func testSiteRulesRoundTrip() throws {
        var settings = InputSourceSettings()
        settings.siteRules = [
            SiteRule(host: "github.com", sourceID: "abc"),
            SiteRule(host: "github.com", keyword: "写评论", sourceID: "pinyin"),
        ]
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(InputSourceSettings.self, from: data)
        XCTAssertEqual(decoded.siteRules, settings.siteRules)
    }

    /// 旧版本的自动学习字段不再读写，配置里残留这些键也能正常解码。
    func testLegacyLearningFieldsAreIgnored() throws {
        let json = """
        {"enabled":true,"learningEnabled":true,"learnCandidates":[{"host":"a.com","keyword":"搜索","sourceID":"abc"}]}
        """
        let settings = try JSONDecoder().decode(InputSourceSettings.self, from: Data(json.utf8))
        XCTAssertTrue(settings.siteRules.isEmpty)
    }
}

/// 浏览器识别是纯字符串判断，能单测的那部分放这儿。
final class BrowserContextReaderTests: XCTestCase {
    func testKnownBrowsersAreSupported() {
        XCTAssertTrue(BrowserContextReader.isSupported("com.google.Chrome"))
        XCTAssertTrue(BrowserContextReader.isSupported("com.apple.Safari"))
        XCTAssertTrue(BrowserContextReader.isSupported("com.microsoft.edgemac"))
    }

    func testNonBrowsersAreNotSupported() {
        XCTAssertFalse(BrowserContextReader.isSupported("com.apple.Terminal"))
        XCTAssertFalse(BrowserContextReader.isSupported(nil))
    }
}

final class InputSourceStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("baton-input-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func testMissingFileReturnsDefaults() throws {
        let store = try InputSourceStore(directory: directory)
        let settings = store.load()
        XCTAssertTrue(settings.enabled)
        XCTAssertTrue(settings.rules.isEmpty)
        XCTAssertTrue(settings.memory.isEmpty)
    }

    func testRoundTrip() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings(enabled: false)
        settings.rules["com.apple.Terminal"] = "com.apple.keylayout.ABC"
        settings.memory["com.tencent.xinWeChat"] = "com.apple.inputmethod.SCIM.ITABC"
        settings.ignored = ["com.jetbrains.intellij"]
        settings.switchDelayMs = 50
        try store.save(settings)

        let loaded = store.load()
        XCTAssertEqual(loaded, settings)
    }
}

/// 服务层的边界：延迟值要收敛，清记忆要真的落盘。
@MainActor
final class InputSourceServiceTests: XCTestCase {
    // setUp / tearDown 在 Xcode 16 的 XCTest 里是非隔离的，这个路径不参与 UI 隔离
    nonisolated(unsafe) private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("baton-input-service-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func testSwitchDelayIsClamped() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.setSwitchDelay(9_999)
        XCTAssertEqual(service.switchDelayMs, 500)
        service.setSwitchDelay(-10)
        XCTAssertEqual(service.switchDelayMs, 0)
        service.setSwitchDelay(100)
        XCTAssertEqual(service.switchDelayMs, 100)
    }

    func testRulesAndIgnoredPersist() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.setRule(bundleID: "com.apple.Terminal", sourceID: "com.apple.keylayout.ABC")
        XCTAssertEqual(service.rule(for: "com.apple.Terminal"), "com.apple.keylayout.ABC")

        service.setIgnored("com.apple.Terminal", true)
        XCTAssertTrue(service.isIgnored("com.apple.Terminal"))
        service.setIgnored("com.apple.Terminal", false)
        XCTAssertFalse(service.isIgnored("com.apple.Terminal"))

        // 重新读一份，确认没只改内存
        let reread = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(reread.rule(for: "com.apple.Terminal"), "com.apple.keylayout.ABC")
    }

    func testClearMemory() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.memory["com.apple.Terminal"] = "com.apple.keylayout.ABC"
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(service.memory.count, 1)
        service.clearMemory()
        XCTAssertTrue(service.memory.isEmpty)
        XCTAssertTrue(try InputSourceStore(directory: directory).load().memory.isEmpty)
    }

    /// 启动时清掉旧版本自动学出来的规则，手工规则保留，并且真的落盘。
    func testLaunchDropsLearnedRulesOnly() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.siteRules = [
            SiteRule(host: "auto.example", keyword: "搜索", sourceID: "abc", learned: true),
            SiteRule(app: "com.alibaba.DingTalkMac", keyword: "搜索", sourceID: "abc", learned: true),
            SiteRule(host: "manual.example", keyword: "搜索", sourceID: "abc"),
        ]
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(service.siteRules.map(\.host), ["manual.example"])
        XCTAssertEqual(try InputSourceStore(directory: directory).load().siteRules.map(\.host),
                       ["manual.example"])
    }

    /// 网站规则改成只按域名生效：旧配置里同一域名的多条输入框规则合并成一条，
    /// 优先留下最近命中过的；App 规则不受影响。
    func testLaunchMergesSiteRulesByHost() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.siteRules = [
            SiteRule(host: "github.com", keyword: "写评论", sourceID: "old"),
            SiteRule(host: "github.com", keyword: "搜索", sourceID: "new", lastUsed: Date()),
            SiteRule(app: "com.alibaba.DingTalkMac", keyword: "搜索", sourceID: "abc"),
        ]
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(service.siteRules.count, 2)
        let site = service.siteRules.first { !$0.isAppRule }
        XCTAssertEqual(site?.host, "github.com")
        XCTAssertEqual(site?.sourceID, "new")
        XCTAssertNil(site?.keyword)
        XCTAssertEqual(service.siteRules.first { $0.isAppRule }?.keyword, "搜索")
    }

    /// 命中时间要落盘，但不必每次命中都写文件。
    func testRuleHitPersistsAtMostOncePerHour() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.siteRules = [
            SiteRule(host: "github.com", keyword: "写评论", sourceID: "pinyin"),
        ]
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        let id = settings.siteRules[0].id
        let first = Date().addingTimeInterval(1)

        service.noteRuleHit(id, now: first)
        XCTAssertEqual(service.lastHit(ruleID: id)?.timeIntervalSince1970 ?? 0,
                       first.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(try store.load().siteRules[0].lastUsed?.timeIntervalSince1970 ?? 0,
                       first.timeIntervalSince1970, accuracy: 1)

        // 一小时内的第二次命中只改内存，不重复写盘
        service.noteRuleHit(id, now: first.addingTimeInterval(60))
        XCTAssertEqual(try store.load().siteRules[0].lastUsed?.timeIntervalSince1970 ?? 0,
                       first.timeIntervalSince1970, accuracy: 1)

        let later = first.addingTimeInterval(7200)
        service.noteRuleHit(id, now: later)
        XCTAssertEqual(try store.load().siteRules[0].lastUsed?.timeIntervalSince1970 ?? 0,
                       later.timeIntervalSince1970, accuracy: 1)
    }

    func testEditingRuleSourcePersists() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.siteRules = [SiteRule(host: "github.com", keyword: "写评论", sourceID: "pinyin")]
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.setSiteRuleSource(id: settings.siteRules[0].id, sourceID: "abc")
        XCTAssertEqual(service.siteRules[0].sourceID, "abc")
        XCTAssertEqual(try store.load().siteRules[0].sourceID, "abc")
    }

    // MARK: - 失效的输入源

    private func installed(_ pairs: (String, String)...) -> [InputSourceInfo] {
        pairs.map { InputSourceInfo(id: $0.0, name: $0.1, isASCIICapable: false, isCurrent: false) }
    }

    /// 换掉输入法后，得过一遍配置才算得出「哪些地方指着它」。
    /// 同一个 App 的规则和记忆指同一个源时只算一个 App。
    func testMissingSourcesCountEveryReference() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.rules["com.apple.Terminal"] = "com.sogou.pinyin"
        settings.memory["com.apple.Terminal"] = "com.sogou.pinyin"
        settings.memory["com.apple.Safari"] = "com.sogou.pinyin"
        settings.addressBarSourceID = "com.sogou.pinyin"
        settings.siteRules = [SiteRule(host: "github.com", keyword: "写评论", sourceID: "com.sogou.pinyin")]
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))

        let missing = try XCTUnwrap(service.missingSources.first)
        XCTAssertEqual(missing.sourceID, "com.sogou.pinyin")
        XCTAssertEqual(missing.appCount, 2)
        XCTAssertEqual(missing.siteRuleCount, 1)
        XCTAssertTrue(missing.addressBar)
        XCTAssertEqual(missing.total, 4)
    }

    /// 一次迁移把四处引用全换掉，并且落盘；其他配置一个字都不动。
    func testMigrateReplacesAllReferencesAndPersists() throws {
        let store = try InputSourceStore(directory: directory)
        var settings = InputSourceSettings()
        settings.rules["com.apple.Terminal"] = "com.old"
        settings.memory["com.apple.Safari"] = "com.old"
        settings.addressBarSourceID = "com.old"
        settings.siteRules = [
            SiteRule(host: "github.com", keyword: "写评论", sourceID: "com.old"),
            SiteRule(host: "gitlab.com", sourceID: "com.apple.keylayout.ABC"),
        ]
        try store.save(settings)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC"),
                                                    ("com.sogou.pinyin", "搜狗拼音")))

        let summary = service.migrateSource(from: "com.old", to: "com.sogou.pinyin")
        XCTAssertEqual(summary.apps, 2)
        XCTAssertEqual(summary.siteRules, 1)
        XCTAssertTrue(summary.addressBar)
        XCTAssertEqual(summary.total, 4)

        XCTAssertEqual(service.rule(for: "com.apple.Terminal"), "com.sogou.pinyin")
        XCTAssertEqual(service.memory["com.apple.Safari"], "com.sogou.pinyin")
        XCTAssertEqual(service.addressBarSourceID, "com.sogou.pinyin")
        XCTAssertEqual(service.siteRules.first { $0.host == "github.com" }?.sourceID, "com.sogou.pinyin")
        // 迁移算一次确认：命中时间刷新到此刻，界面上的「上次命中」跟着更新
        XCTAssertNotNil(service.siteRules.first { $0.host == "github.com" }?.lastUsed)
        // 没指向旧源的那条不能被顺手改掉
        XCTAssertEqual(service.siteRules.first { $0.host == "gitlab.com" }?.sourceID, "com.apple.keylayout.ABC")
        // 迁移后 service 会用真实的 TIS 列表再对一次账；测试里没有这个源，手动喂一遍
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC"),
                                                    ("com.sogou.pinyin", "搜狗拼音")))
        XCTAssertTrue(service.missingSources.isEmpty)

        let reread = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(reread.rule(for: "com.apple.Terminal"), "com.sogou.pinyin")
        XCTAssertEqual(reread.siteRules.first { $0.host == "github.com" }?.sourceID, "com.sogou.pinyin")
    }

    /// 目标源本身不可用时拒绝迁移：把一堆配置迁到一个不存在的源等于集体失效。
    func testMigrateToUnavailableSourceIsRejected() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.setRule(bundleID: "com.apple.Terminal", sourceID: "com.old")
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))

        let summary = service.migrateSource(from: "com.old", to: "com.not.installed")
        XCTAssertTrue(summary.isEmpty)
        XCTAssertEqual(service.rule(for: "com.apple.Terminal"), "com.old")
    }

    /// 读不到输入法列表（TIS 异常、无图形会话）时保持上次的判断：
    /// 误判成「全部失效」会让用户一点迁移就把所有配置改成同一个源。
    func testEmptySourceListKeepsPreviousVerdict() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.setRule(bundleID: "com.apple.Terminal", sourceID: "com.old")
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))
        XCTAssertEqual(service.missingSources.count, 1)

        service.refreshSourceAvailability([])
        XCTAssertEqual(service.missingSources.count, 1)
        XCTAssertTrue(service.isSourceAvailable("com.apple.keylayout.ABC"))
    }

    /// 卸载后系统查不到名字了，但提示里得能说出它叫什么。
    func testSourceNameSurvivesUninstall() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.setRule(bundleID: "com.apple.Terminal", sourceID: "com.old")
        service.refreshSourceAvailability(installed(("com.old", "搜狗拼音")))
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))

        XCTAssertEqual(service.sourceName(id: "com.old"), "搜狗拼音")
        XCTAssertEqual(service.missingSources.first?.name, "搜狗拼音")
    }

    // MARK: - 补切判定

    /// 切完 250ms 被系统 / 输入法弹回，场景没变、用户没动手：补切一次
    func testRetriesWhenSourceWasBouncedBack() {
        XCTAssertTrue(InputSourceService.shouldRetry(
            after: "com.apple.keylayout.ABC",
            target: "com.bytedance.inputmethod.doubaoime.pinyin",
            scene: "com.tencent.xinWeChat|-|false",
            currentScene: "com.tencent.xinWeChat|-|false",
            enabled: true,
            userOverride: false))
    }

    /// 目标已经生效，没什么可补的
    func testNoRetryWhenTargetAlreadyActive() {
        XCTAssertFalse(InputSourceService.shouldRetry(
            after: "com.bytedance.inputmethod.doubaoime.pinyin",
            target: "com.bytedance.inputmethod.doubaoime.pinyin",
            scene: "com.tencent.xinWeChat|-|false",
            currentScene: "com.tencent.xinWeChat|-|false",
            enabled: true,
            userOverride: false))
    }

    /// 场景变了（换 App、换输入框、进出地址栏），源跟着变是应该的，别抢回来
    func testNoRetryAfterSceneChanged() {
        XCTAssertFalse(InputSourceService.shouldRetry(
            after: "com.apple.keylayout.ABC",
            target: "com.bytedance.inputmethod.doubaoime.pinyin",
            scene: "com.google.Chrome|-|false",
            currentScene: "com.google.Chrome|搜索|false",
            enabled: true,
            userOverride: false))
    }

    /// 用户自己换过源，尊重他的选择
    func testNoRetryWhenUserTookOver() {
        XCTAssertFalse(InputSourceService.shouldRetry(
            after: "com.apple.keylayout.ABC",
            target: "com.bytedance.inputmethod.doubaoime.pinyin",
            scene: "com.tencent.xinWeChat|-|false",
            currentScene: "com.tencent.xinWeChat|-|false",
            enabled: true,
            userOverride: true))
    }

    /// 关掉自动切换后不再补切
    func testNoRetryWhenDisabled() {
        XCTAssertFalse(InputSourceService.shouldRetry(
            after: "com.apple.keylayout.ABC",
            target: "com.bytedance.inputmethod.doubaoime.pinyin",
            scene: "com.tencent.xinWeChat|-|false",
            currentScene: "com.tencent.xinWeChat|-|false",
            enabled: false,
            userOverride: false))
    }
}

/// CJKV 修复：把系统的 Carbon 修饰键位翻译成 CGEvent 的标志位。
final class CJKVFixTests: XCTestCase {
    func testCarbonModifiersMapToCGEvents() {
        XCTAssertTrue(CJKVFix.flags(fromCarbon: 0).isEmpty)
        XCTAssertEqual(CJKVFix.flags(fromCarbon: 262144), [.maskControl])
        XCTAssertEqual(CJKVFix.flags(fromCarbon: 131072 | 524288 | 1048576),
                       [.maskShift, .maskAlternate, .maskCommand])
    }
}
