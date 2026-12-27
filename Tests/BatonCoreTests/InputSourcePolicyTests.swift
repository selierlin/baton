import XCTest
@testable import BatonCore

final class InputSourceIdentityTests: XCTestCase {
    func testPersistentIDRoundTrip() {
        let id = InputSourceIdentity(sourceID: "com.apple.inputmethod.SCIM.ITABC",
                                     inputModeID: "com.apple.inputmethod.SCIM.ITABC.pinyin")
        XCTAssertEqual(id.persistentID, "com.apple.inputmethod.SCIM.ITABC::com.apple.inputmethod.SCIM.ITABC.pinyin")
        XCTAssertEqual(InputSourceIdentity(persistentID: id.persistentID), id)
    }

    func testLegacySourceIDStaysValid() {
        let id = InputSourceIdentity(persistentID: "com.apple.keylayout.ABC")
        XCTAssertEqual(id.sourceID, "com.apple.keylayout.ABC")
        XCTAssertNil(id.inputModeID)
        XCTAssertEqual(id.persistentID, "com.apple.keylayout.ABC")
    }

    func testEmptyModeFoldsToSourceID() {
        let id = InputSourceIdentity(sourceID: "com.apple.keylayout.ABC", inputModeID: "  ")
        XCTAssertNil(id.inputModeID)
        XCTAssertEqual(id.persistentID, "com.apple.keylayout.ABC")
    }

    func testSourceIDOnlyTargetMatchesModeLevelActual() {
        let target = InputSourceIdentity(persistentID: "com.bytedance.inputmethod.doubaoime.pinyin")
        let actual = InputSourceIdentity(persistentID: "com.bytedance.inputmethod.doubaoime.pinyin::com.bytedance.inputmethod.doubaoime.pinyin")
        XCTAssertTrue(target.matches(actual))
        // 反向不成立：带 mode 的一侧要求对方也有 mode
        XCTAssertFalse(actual.matches(target))
        XCTAssertTrue(InputSourceIdentity.sameSource(target, actual))
    }

    func testModeLevelTargetDoesNotMatchOtherMode() {
        let target = InputSourceIdentity(persistentID: "com.apple.inputmethod.SCIM.ITABC::a")
        let other = InputSourceIdentity(persistentID: "com.apple.inputmethod.SCIM.ITABC::b")
        XCTAssertFalse(target.matches(other))
        XCTAssertFalse(InputSourceIdentity.sameSource(target, other))
    }

    func testWhitespaceIsTrimmed() {
        let id = InputSourceIdentity(persistentID: " com.apple.keylayout.ABC :: ")
        XCTAssertEqual(id.sourceID, "com.apple.keylayout.ABC")
        XCTAssertNil(id.inputModeID)
    }
}

final class InputSourcePolicyTests: XCTestCase {
    private let abc = "com.apple.keylayout.ABC"
    private let pinyin = "com.apple.inputmethod.SCIM.ITABC::com.apple.inputmethod.SCIM.ITABC.pinyin"

    private func app(_ bundleID: String = "com.apple.Terminal") -> InputSourceContext {
        .app(bundleID: bundleID)
    }

    private func browser(host: String? = "github.com",
                         url: String? = nil,
                         addressBar: Bool = false) -> InputSourceContext {
        .browser(bundleID: "com.google.Chrome",
                 host: host,
                 url: url.flatMap(URL.init(string:)),
                 isFocusedOnAddressBar: addressBar)
    }

    // MARK: - 开关与忽略

    func testGlobalSwitchOffMeansNoIntervention() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc)
        configuration.enabled = false
        XCTAssertNil(InputSourcePolicy.resolve(app(), configuration: configuration))
    }

    func testIgnoredAppBreaksEvenFloatingDefault() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, ignored: ["com.apple.Terminal"])
        let rule = InputSourceAppRule(forcedSourceID: pinyin)
        configuration.apps["com.apple.Terminal"] = rule
        XCTAssertNil(InputSourcePolicy.resolve(app(), configuration: configuration))
    }

    // MARK: - 浮动 App

    func testFloatingAppUsesOnlyItsOwnRule() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc)
        configuration.floatingApps["com.apple.Spotlight"] = pinyin
        let resolution = InputSourcePolicy.resolve(.floatingApp(bundleID: "com.apple.Spotlight"),
                                                   configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: pinyin))
        XCTAssertEqual(resolution?.reason, .floatingApp)
    }

    func testFloatingAppWithoutRuleDoesNotFallBackToDefault() {
        let configuration = InputSourceConfiguration(defaultSourceID: abc)
        XCTAssertNil(InputSourcePolicy.resolve(.floatingApp(bundleID: "com.apple.Spotlight"),
                                               configuration: configuration))
    }

    func testFloatingAppIsNeverCached() {
        let context = InputSourceContext.floatingApp(bundleID: "com.apple.Spotlight")
        var configuration = InputSourceConfiguration(defaultSourceID: abc)
        configuration.memory["app:com.apple.Spotlight"] = pinyin
        XCTAssertNil(context.cacheKey)
        XCTAssertNil(InputSourcePolicy.resolve(context, configuration: configuration))
        XCTAssertFalse(InputSourcePolicy.needsCache(context, configuration))
    }

    // MARK: - 决策顺序

    func testAppRuleWinsOverGlobalDefault() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: pinyin)
        let resolution = InputSourcePolicy.resolve(app(), configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: pinyin))
        XCTAssertEqual(resolution?.reason, .appRule)
    }

    func testGlobalDefaultAppliesToAppWithoutRule() {
        let configuration = InputSourceConfiguration(defaultSourceID: abc)
        let resolution = InputSourcePolicy.resolve(app("com.tencent.xinWeChat"), configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: abc))
        XCTAssertEqual(resolution?.reason, .defaultSource)
    }

    func testNoDefaultAndNoRuleMeansNoIntervention() {
        let configuration = InputSourceConfiguration()
        XCTAssertNil(InputSourcePolicy.resolve(app(), configuration: configuration))
    }

    // MARK: - 缓存

    func testCacheOverridesForcedRuleWhenGlobalRestoreIsOn() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, restorePreviouslyUsed: true)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc)
        configuration.memory["app:com.apple.Terminal"] = pinyin
        let resolution = InputSourcePolicy.resolve(app(), configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: pinyin))
        XCTAssertEqual(resolution?.reason, .cache)
    }

    func testForcedRuleWinsOverCacheByDefault() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc)
        XCTAssertFalse(configuration.restorePreviouslyUsed)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc)
        configuration.memory["app:com.apple.Terminal"] = pinyin
        let resolution = InputSourcePolicy.resolve(app(), configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: abc))
        XCTAssertEqual(resolution?.reason, .appRule)
    }

    func testCacheIsIgnoredWhenGlobalRestoreIsOff() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, restorePreviouslyUsed: false)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc)
        configuration.memory["app:com.apple.Terminal"] = pinyin
        let resolution = InputSourcePolicy.resolve(app(), configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: abc))
        XCTAssertEqual(resolution?.reason, .appRule)
    }

    func testAppRuleCanOptInWhenGlobalRestoreIsOff() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, restorePreviouslyUsed: false)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc, restore: .restore)
        configuration.memory["app:com.apple.Terminal"] = pinyin
        XCTAssertEqual(InputSourcePolicy.resolve(app(), configuration: configuration)?.reason, .cache)
    }

    func testAppRuleCanOptOutWhenGlobalRestoreIsOn() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, restorePreviouslyUsed: true)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc, restore: .useDefault)
        configuration.memory["app:com.apple.Terminal"] = pinyin
        XCTAssertEqual(InputSourcePolicy.resolve(app(), configuration: configuration)?.reason, .appRule)
    }

    func testShouldCacheSkipsSourceEqualToBaseline() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, restorePreviouslyUsed: true)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc)
        XCTAssertFalse(InputSourcePolicy.shouldCache(app(),
                                                     source: InputSourceID(persistentID: abc),
                                                     configuration: configuration))
        XCTAssertTrue(InputSourcePolicy.shouldCache(app(),
                                                    source: InputSourceID(persistentID: pinyin),
                                                    configuration: configuration))
    }

    func testShouldCacheIsFalseWhenGlobalRestoreIsOff() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc)
        configuration.apps["com.apple.Terminal"] = InputSourceAppRule(forcedSourceID: abc)
        XCTAssertFalse(InputSourcePolicy.shouldCache(app(),
                                                     source: InputSourceID(persistentID: pinyin),
                                                     configuration: configuration))
    }

    func testShouldCacheWhenNoBaselineEverWrites() {
        let configuration = InputSourceConfiguration(restorePreviouslyUsed: true)
        XCTAssertTrue(InputSourcePolicy.shouldCache(app(),
                                                    source: InputSourceID(persistentID: pinyin),
                                                    configuration: configuration))
    }

    func testShouldCacheIsFalseForAddressBarAndFloating() {
        let configuration = InputSourceConfiguration(defaultSourceID: abc)
        XCTAssertFalse(InputSourcePolicy.shouldCache(browser(addressBar: true),
                                                     source: InputSourceID(persistentID: pinyin),
                                                     configuration: configuration))
        XCTAssertFalse(InputSourcePolicy.shouldCache(.floatingApp(bundleID: "com.apple.Spotlight"),
                                                     source: InputSourceID(persistentID: pinyin),
                                                     configuration: configuration))
    }

    // MARK: - 地址栏与网站规则

    func testAddressBarWinsOverSiteRule() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, addressBarSourceID: pinyin)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: abc)
        ]
        let resolution = InputSourcePolicy.resolve(browser(addressBar: true), configuration: configuration)
        XCTAssertEqual(resolution?.target, InputSourceID(persistentID: pinyin))
        XCTAssertEqual(resolution?.reason, .addressBar)
    }

    func testAddressBarWithNilSourceFallsBackToSiteRule() {
        var configuration = InputSourceConfiguration(defaultSourceID: pinyin)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: abc)
        ]
        XCTAssertEqual(InputSourcePolicy.resolve(browser(addressBar: true), configuration: configuration)?.reason,
                       .browserRule)
    }

    func testSiteRuleMatchesSubdomainAndIgnoresCaseAndPort() {
        var configuration = InputSourceConfiguration(defaultSourceID: pinyin)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "GitHub.com", sourceID: abc)
        ]
        for host in ["github.com", "gist.github.com", "github.com:443", "www.github.com"] {
            XCTAssertEqual(InputSourcePolicy.resolve(browser(host: host), configuration: configuration)?.target,
                           InputSourceID(persistentID: abc), host)
        }
        XCTAssertEqual(InputSourcePolicy.resolve(browser(host: "notgithub.com"), configuration: configuration)?.reason,
                       .defaultSource)
    }

    func testDomainRuleRequiresExactHost() {
        var configuration = InputSourceConfiguration(defaultSourceID: pinyin)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domain, value: "github.com", sourceID: abc)
        ]
        XCTAssertEqual(InputSourcePolicy.resolve(browser(host: "github.com"), configuration: configuration)?.reason,
                       .browserRule)
        XCTAssertEqual(InputSourcePolicy.resolve(browser(host: "gist.github.com"), configuration: configuration)?.reason,
                       .defaultSource)
    }

    func testURLRegexRule() {
        var configuration = InputSourceConfiguration(defaultSourceID: pinyin)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .urlRegex, value: "github\\.com/.*/issues", sourceID: abc)
        ]
        XCTAssertEqual(InputSourcePolicy.resolve(
            browser(host: "github.com", url: "https://github.com/selier/baton/issues/1"),
            configuration: configuration)?.reason,
            .browserRule)
        XCTAssertEqual(InputSourcePolicy.resolve(
            browser(host: "github.com", url: "https://github.com/selier/baton"),
            configuration: configuration)?.reason,
            .defaultSource)
    }

    func testDisabledAndEmptyRulesAreSkipped() {
        var configuration = InputSourceConfiguration(defaultSourceID: pinyin)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: "", disabled: false),
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: abc, disabled: true),
        ]
        XCTAssertEqual(InputSourcePolicy.resolve(browser(), configuration: configuration)?.reason,
                       .defaultSource)
    }

    func testFirstEnabledMatchingRuleWins() {
        var configuration = InputSourceConfiguration(defaultSourceID: nil)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "example.com", sourceID: pinyin),
            InputSourceBrowserRule(type: .domain, value: "app.example.com", sourceID: abc),
        ]
        XCTAssertEqual(InputSourcePolicy.resolve(browser(host: "app.example.com"), configuration: configuration)?.target,
                       InputSourceID(persistentID: pinyin))
    }

    func testSiteRuleRestorePolicyOverridesGlobal() {
        var configuration = InputSourceConfiguration(defaultSourceID: abc, restorePreviouslyUsed: false)
        configuration.browserRules = [
            InputSourceBrowserRule(type: .domainSuffix, value: "github.com", sourceID: abc, restore: .restore)
        ]
        configuration.memory["site:com.google.Chrome|github.com"] = pinyin
        XCTAssertEqual(InputSourcePolicy.resolve(browser(), configuration: configuration)?.reason, .cache)

        configuration.browserRules[0].restore = .useDefault
        configuration.restorePreviouslyUsed = true
        XCTAssertEqual(InputSourcePolicy.resolve(browser(), configuration: configuration)?.reason, .browserRule)
    }

    // MARK: - CJKV 修复前置门

    func testCJKVFixIsOffByDefault() {
        let configuration = InputSourceConfiguration()
        XCTAssertNil(InputSourcePolicy.cjkvStrategy(for: app(), isCJKV: true,
                                                     configuration: configuration))
    }

    func testCJKVFixSkipsNonCJKV() {
        let configuration = InputSourceConfiguration(cjkvFixEnabled: true)
        XCTAssertNil(InputSourcePolicy.cjkvStrategy(for: app(), isCJKV: false,
                                                     configuration: configuration))
    }

    func testTemporaryWindowIsSkippedForFloatingApp() {
        let configuration = InputSourceConfiguration(cjkvFixEnabled: true,
                                                     cjkvFixStrategy: .temporaryInputWindow)
        XCTAssertNil(InputSourcePolicy.cjkvStrategy(for: .floatingApp(bundleID: "com.apple.Spotlight"),
                                                     isCJKV: true,
                                                     configuration: configuration))
    }

    func testShortcutStrategyWorksForFloatingApp() {
        let configuration = InputSourceConfiguration(cjkvFixEnabled: true,
                                                     cjkvFixStrategy: .previousInputSourceShortcut)
        XCTAssertEqual(InputSourcePolicy.cjkvStrategy(for: .floatingApp(bundleID: "com.apple.Spotlight"),
                                                       isCJKV: true,
                                                       configuration: configuration),
                       .previousInputSourceShortcut)
    }

    func testTemporaryWindowIsUsedForNormalApp() {
        let configuration = InputSourceConfiguration(cjkvFixEnabled: true,
                                                     cjkvFixStrategy: .temporaryInputWindow)
        XCTAssertEqual(InputSourcePolicy.cjkvStrategy(for: app(), isCJKV: true,
                                                       configuration: configuration),
                       .temporaryInputWindow)
        XCTAssertEqual(InputSourcePolicy.cjkvStrategy(for: nil, isCJKV: true,
                                                       configuration: configuration),
                       .temporaryInputWindow)
    }

    func testAddressBarContextHasNoCacheKey() {
        XCTAssertNil(browser(addressBar: true).cacheKey)
        XCTAssertEqual(browser().cacheKey, "site:com.google.Chrome|github.com")
        XCTAssertNil(browser(host: nil).cacheKey)
    }
}

final class InputSourceConfigurationTests: XCTestCase {
    func testDecodeToleratesMissingFields() throws {
        let data = Data(#"{ "enabled": false }"#.utf8)
        let configuration = try JSONDecoder().decode(InputSourceConfiguration.self, from: data)
        XCTAssertEqual(configuration.version, 0)
        XCTAssertFalse(configuration.enabled)
        XCTAssertFalse(configuration.restorePreviouslyUsed)
        XCTAssertNil(configuration.defaultSourceID)
        XCTAssertTrue(configuration.apps.isEmpty)
    }

    func testRoundTrip() throws {
        var original = InputSourceConfiguration(
            defaultSourceID: "com.apple.keylayout.ABC",
            addressBarSourceID: nil,
            apps: ["com.apple.Terminal": InputSourceAppRule(forcedSourceID: "com.apple.keylayout.ABC",
                                                            restore: .useDefault,
                                                            hideIndicator: true)],
            floatingApps: ["com.apple.Spotlight": "com.apple.keylayout.ABC"],
            browserRules: [InputSourceBrowserRule(type: .domainSuffix,
                                                  value: "github.com",
                                                  sourceID: "com.apple.keylayout.ABC",
                                                  restore: .useDefault)],
            memory: ["app:com.tencent.xinWeChat": "com.apple.inputmethod.SCIM.ITABC"],
            ignored: ["com.apple.Safari"],
            sourceNames: ["com.apple.keylayout.ABC": "ABC"]
        )
        original.version = 2

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(InputSourceConfiguration.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testUnknownFieldsAreIgnored() throws {
        let json = #"""
        {
          "version": 2,
          "enabled": true,
          "futureField": {"anything": 1},
          "apps": {
            "com.apple.Terminal": {"forcedSourceID": "com.apple.keylayout.ABC", "future": true}
          }
        }
        """#
        let configuration = try JSONDecoder().decode(InputSourceConfiguration.self,
                                                     from: Data(json.utf8))
        XCTAssertEqual(configuration.apps["com.apple.Terminal"]?.forcedSourceID, "com.apple.keylayout.ABC")
        XCTAssertEqual(configuration.apps["com.apple.Terminal"]?.restore, .inherit)
    }
}
