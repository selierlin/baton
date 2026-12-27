import XCTest
@testable import BatonCore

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

/// Spotlight 两代进程都要认，别的启动器先不管。
final class SpotlightPanelWatcherTests: XCTestCase {
    func testRecognizesBothSpotlightHosts() {
        XCTAssertTrue(SpotlightPanelWatcher.isSpotlight("com.apple.Spotlight"))
        XCTAssertTrue(SpotlightPanelWatcher.isSpotlight("com.apple.campo"))
        XCTAssertFalse(SpotlightPanelWatcher.isSpotlight("com.raycast.macos"))
        XCTAssertFalse(SpotlightPanelWatcher.isSpotlight("com.apple.Safari"))
        XCTAssertFalse(SpotlightPanelWatcher.isSpotlight(nil))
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
        let configuration = store.load()
        XCTAssertTrue(configuration.enabled)
        XCTAssertTrue(configuration.apps.isEmpty)
        XCTAssertTrue(configuration.memory.isEmpty)
        XCTAssertEqual(configuration.version, InputSourceConfiguration.currentVersion)
    }

    func testRoundTrip() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration(enabled: false)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: "com.apple.keylayout.ABC")
        configuration.memory["app:com.tencent.xinWeChat"] = "com.apple.inputmethod.SCIM.ITABC"
        configuration.ignored = ["com.jetbrains.intellij"]
        try store.save(configuration)

        XCTAssertEqual(store.load(), configuration)
    }

    /// 没有 version 的老文件不能被当成 v2 读成一份空配置
    func testLegacyFileIsNotLoadedAsCurrent() throws {
        let store = try InputSourceStore(directory: directory)
        let legacy = LegacyInputSourceSettings(enabled: false, rules: ["a": "b"])
        try JSONEncoder().encode(legacy).write(to: store.url)

        XCTAssertNil(store.loadCurrent())
        XCTAssertEqual(store.loadLegacy()?.rules["a"], "b")
    }
}

/// 服务层的边界：配置读写、迁移、失效源、命中时间。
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

    private func installed(_ pairs: (String, String)...) -> [InputSourceInfo] {
        pairs.map { InputSourceInfo(id: $0.0, name: $0.1, isASCIICapable: false, isCurrent: false) }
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

    func testRestorePolicyPersists() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertFalse(service.restorePreviouslyUsed)
        service.setRestorePreviouslyUsed(true)
        XCTAssertTrue(service.restorePreviouslyUsed)

        let reread = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertTrue(reread.restorePreviouslyUsed)
    }

    func testMemoryFacadeOnlyExposesApps() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.memory = [
            "app:com.apple.Terminal": "com.apple.keylayout.ABC",
            "site:com.google.Chrome|github.com": "pinyin",
        ]
        try store.save(configuration)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(service.memory, ["com.apple.Terminal": "com.apple.keylayout.ABC"])
        XCTAssertEqual(service.memoryCount, 2)
    }

    func testClearMemory() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.memory["app:com.apple.Terminal"] = "com.apple.keylayout.ABC"
        try store.save(configuration)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(service.memoryCount, 1)
        service.clearMemory()
        XCTAssertTrue(service.memory.isEmpty)
        XCTAssertEqual(service.memoryCount, 0)
        XCTAssertTrue(try InputSourceStore(directory: directory).load().memory.isEmpty)
    }

    /// v1 文件启动时迁到 v2，原文件留一份备份。
    func testLegacyFileMigratesOnLaunch() throws {
        let store = try InputSourceStore(directory: directory)
        let legacy = LegacyInputSourceSettings(
            rules: ["com.apple.Terminal": "com.apple.keylayout.ABC"],
            memory: ["com.tencent.xinWeChat": "com.apple.inputmethod.SCIM.ITABC"],
            addressBarSourceID: "com.apple.keylayout.ABC",
            siteRules: [
                LegacySiteRule(host: "github.com", sourceID: "com.apple.keylayout.ABC"),
                LegacySiteRule(app: "com.alibaba.DingTalkMac", keyword: "搜索", sourceID: "abc"),
            ]
        )
        try JSONEncoder().encode(legacy).write(to: store.url)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(service.configuration.version, 2)
        XCTAssertEqual(service.rule(for: "com.apple.Terminal"), "com.apple.keylayout.ABC")
        XCTAssertEqual(service.memory["com.tencent.xinWeChat"], "com.apple.inputmethod.SCIM.ITABC")
        XCTAssertEqual(service.browserRules.map(\.value), ["github.com"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.legacyBackupURL.path))
        // 已经是 v2 了，第二次启动不会再迁一次
        XCTAssertNotNil(store.loadCurrent())
        XCTAssertNil(store.loadLegacy())
    }

    /// 命中时间要落盘，但不必每次命中都写文件。
    func testRuleHitPersistsAtMostOncePerHour() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: "pinyin"),
        ]
        try store.save(configuration)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        let id = configuration.browserRules[0].id
        let first = Date().addingTimeInterval(1)

        service.noteRuleHit(id, now: first)
        XCTAssertEqual(service.lastHit(ruleID: id)?.timeIntervalSince1970 ?? 0,
                       first.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(try store.load().browserRules[0].lastUsed?.timeIntervalSince1970 ?? 0,
                       first.timeIntervalSince1970, accuracy: 1)

        // 一小时内的第二次命中只改内存，不重复写盘
        service.noteRuleHit(id, now: first.addingTimeInterval(60))
        XCTAssertEqual(try store.load().browserRules[0].lastUsed?.timeIntervalSince1970 ?? 0,
                       first.timeIntervalSince1970, accuracy: 1)

        let later = first.addingTimeInterval(7200)
        service.noteRuleHit(id, now: later)
        XCTAssertEqual(try store.load().browserRules[0].lastUsed?.timeIntervalSince1970 ?? 0,
                       later.timeIntervalSince1970, accuracy: 1)
    }

    func testEditingBrowserRuleSourcePersists() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: "pinyin"),
        ]
        try store.save(configuration)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        let id = configuration.browserRules[0].id
        service.setBrowserRuleSource(id: id, sourceID: "abc")
        XCTAssertEqual(service.browserRules[0].sourceID, "abc")
        XCTAssertEqual(try store.load().browserRules[0].sourceID, "abc")
    }

    func testAddingBrowserRuleNormalizesHostAndDeduplicates() throws {
        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.addBrowserRule(InputSourceBrowserRule(type: .domainSuffix,
                                                      value: "https://GitHub.com/a/b",
                                                      sourceID: "pinyin"))
        service.addBrowserRule(InputSourceBrowserRule(type: .domainSuffix,
                                                      value: "github.com",
                                                      sourceID: "abc"))
        XCTAssertEqual(service.browserRules.count, 1)
        XCTAssertEqual(service.browserRules[0].value, "github.com")
        XCTAssertEqual(service.browserRules[0].sourceID, "abc")
    }

    // MARK: - 失效的输入源

    /// 换掉输入法后，得过一遍配置才算得出「哪些地方指着它」。
    /// 同一个 App 的规则和记忆指同一个源时只算一个 App。
    func testMissingSourcesCountEveryReference() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: "com.sogou.pinyin")
        configuration.memory["app:com.apple.Terminal"] = "com.sogou.pinyin"
        configuration.memory["app:com.apple.Safari"] = "com.sogou.pinyin"
        configuration.addressBarSourceID = "com.sogou.pinyin"
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: "com.sogou.pinyin"),
        ]
        try store.save(configuration)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))

        let missing = try XCTUnwrap(service.missingSources.first)
        XCTAssertEqual(missing.sourceID, "com.sogou.pinyin")
        XCTAssertEqual(missing.appCount, 2)
        XCTAssertEqual(missing.siteRuleCount, 1)
        XCTAssertTrue(missing.addressBar)
        XCTAssertEqual(missing.total, 4)
    }

    /// 一次迁移把各处引用全换掉，并且落盘；其他配置一个字都不动。
    func testMigrateReplacesAllReferencesAndPersists() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: "com.old")
        configuration.memory["app:com.apple.Safari"] = "com.old"
        configuration.addressBarSourceID = "com.old"
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: "com.old"),
            InputSourceBrowserRule(type: .domainSuffix, value: "gitlab.com",
                                   sourceID: "com.apple.keylayout.ABC"),
        ]
        try store.save(configuration)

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
        XCTAssertEqual(service.browserRules.first { $0.value == "github.com" }?.sourceID,
                       "com.sogou.pinyin")
        // 迁移算一次确认：命中时间刷新到此刻，界面上的「上次命中」跟着更新
        XCTAssertNotNil(service.browserRules.first { $0.value == "github.com" }?.lastUsed)
        // 没指向旧源的那条不能被顺手改掉
        XCTAssertEqual(service.browserRules.first { $0.value == "gitlab.com" }?.sourceID,
                       "com.apple.keylayout.ABC")
        // 迁移后 service 会用真实的 TIS 列表再对一次账；测试里没有这个源，手动喂一遍
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC"),
                                                    ("com.sogou.pinyin", "搜狗拼音")))
        XCTAssertTrue(service.missingSources.isEmpty)

        let reread = try InputSourceService(hub: EventHub(), directory: directory)
        XCTAssertEqual(reread.rule(for: "com.apple.Terminal"), "com.sogou.pinyin")
        XCTAssertEqual(reread.browserRules.first { $0.value == "github.com" }?.sourceID,
                       "com.sogou.pinyin")
    }

    /// Spotlight 也是一处独立引用：失效时要能提示，迁移时跟着换掉。
    func testSpotlightSourceIsCountedAndMigrated() throws {
        let store = try InputSourceStore(directory: directory)
        var configuration = InputSourceConfiguration()
        configuration.floatingApps["com.apple.Spotlight"] = "com.old"
        try store.save(configuration)

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))

        let missing = try XCTUnwrap(service.missingSources.first)
        XCTAssertTrue(missing.spotlight)
        XCTAssertEqual(missing.total, 1)

        let summary = service.migrateSource(from: "com.old", to: "com.apple.keylayout.ABC")
        XCTAssertTrue(summary.spotlight)
        XCTAssertEqual(summary.total, 1)
        XCTAssertEqual(service.spotlightSourceID, "com.apple.keylayout.ABC")
    }

    /// 全局默认源被卸载后也要提示，否则每次切 App 都会静默失败。
    func testMissingDefaultSourceIsReported() throws {
        let store = try InputSourceStore(directory: directory)
        try store.save(InputSourceConfiguration(defaultSourceID: "com.gone"))

        let service = try InputSourceService(hub: EventHub(), directory: directory)
        service.refreshSourceAvailability(installed(("com.apple.keylayout.ABC", "ABC")))

        let missing = try XCTUnwrap(service.missingSources.first { $0.sourceID == "com.gone" })
        XCTAssertTrue(missing.defaultSource)
        XCTAssertEqual(missing.total, 1)
        XCTAssertTrue(missing.breakdown.contains("全局默认"))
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

    /// 关掉总开关后不写缓存：否则用户手动换的源会被当成「这个 App 的习惯」记下来。
    func testDisabledConfigurationDoesNotCache() {
        var configuration = InputSourceConfiguration(enabled: false)
        configuration.memory["app:com.apple.Terminal"] = "old"
        let context = InputSourceContext.app(bundleID: "com.apple.Terminal")
        XCTAssertFalse(InputSourcePolicy.shouldCache(
            context,
            source: InputSourceID(persistentID: "com.apple.keylayout.ABC"),
            configuration: configuration
        ))
    }
}
