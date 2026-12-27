import XCTest
@testable import BatonCore

@MainActor
final class InputSourceTriggerContextTests: XCTestCase {
    func testUnknownWithPermissionIsTreatedAsTransient() {
        XCTAssertTrue(InputSourceTriggers.isTransientUnknown(.unknown, axTrusted: true))
    }

    func testUnknownWithoutPermissionDegrades() {
        XCTAssertFalse(InputSourceTriggers.isTransientUnknown(.unknown, axTrusted: false))
        XCTAssertFalse(InputSourceTriggers.isTransientUnknown(
            BrowserContext(kind: .page, host: "github.com"), axTrusted: true))
    }

    func testUnknownFocusDegradesToAppContext() {
        let context = InputSourceTriggers.makeContext(
            bundleID: "com.google.Chrome",
            focus: .unknown
        )
        XCTAssertEqual(context, .app(bundleID: "com.google.Chrome"))
    }

    func testAddressBarMapsToBrowserWithoutHost() {
        let context = InputSourceTriggers.makeContext(
            bundleID: "com.google.Chrome",
            focus: BrowserContext(kind: .addressBar, host: "github.com")
        )
        XCTAssertEqual(context, .browser(bundleID: "com.google.Chrome",
                                         host: nil,
                                         url: nil,
                                         isFocusedOnAddressBar: true))
    }

    func testPageKeepsHostAndIsNotAddressBar() {
        let context = InputSourceTriggers.makeContext(
            bundleID: "com.google.Chrome",
            focus: BrowserContext(kind: .page, host: "github.com")
        )
        XCTAssertEqual(context, .browser(bundleID: "com.google.Chrome",
                                         host: "github.com",
                                         url: nil,
                                         isFocusedOnAddressBar: false))
    }

    func testFieldKeepsHost() {
        let context = InputSourceTriggers.makeContext(
            bundleID: "com.apple.Safari",
            focus: BrowserContext(kind: .field, host: "example.com")
        )
        XCTAssertEqual(context, .browser(bundleID: "com.apple.Safari",
                                         host: "example.com",
                                         url: nil,
                                         isFocusedOnAddressBar: false))
    }
}

final class InputSourceMigrationTests: XCTestCase {
    func testLegacyFieldsAreMovedAndFieldRulesDropped() {
        let legacy = LegacyInputSourceSettings(
            enabled: true,
            rules: ["com.apple.Terminal": "com.apple.keylayout.ABC"],
            memory: ["com.tencent.xinWeChat": "com.apple.inputmethod.SCIM.ITABC"],
            ignored: ["com.apple.Safari"],
            addressBarSourceID: "com.apple.keylayout.ABC",
            spotlightSourceID: "com.apple.keylayout.ABC",
            siteRules: [
                LegacySiteRule(host: "github.com", sourceID: "com.apple.keylayout.ABC"),
                LegacySiteRule(host: "", app: "com.tencent.xinWeChat", keyword: "搜索",
                         sourceID: "com.apple.keylayout.ABC"),
                LegacySiteRule(host: "", app: "com.tencent.xinWeChat", keyword: "聊天",
                         sourceID: "com.apple.inputmethod.SCIM.ITABC"),
            ],
            sourceNames: ["com.apple.keylayout.ABC": "ABC"]
        )

        var dropped = 0
        let configuration = InputSourceConfiguration(legacy: legacy,
                                                     defaultSourceID: "com.apple.keylayout.ABC",
                                                     droppedFieldRuleCount: &dropped)

        XCTAssertEqual(configuration.version, 2)
        XCTAssertEqual(dropped, 2)
        XCTAssertEqual(configuration.apps["com.apple.Terminal"]?.forcedSourceID, "com.apple.keylayout.ABC")
        XCTAssertEqual(configuration.memory["app:com.tencent.xinWeChat"],
                       "com.apple.inputmethod.SCIM.ITABC")
        XCTAssertEqual(configuration.floatingApps["com.apple.Spotlight"], "com.apple.keylayout.ABC")
        XCTAssertEqual(configuration.browserRules.count, 1)
        XCTAssertEqual(configuration.browserRules.first?.type, .domainSuffix)
        XCTAssertEqual(configuration.browserRules.first?.value, "github.com")
        XCTAssertEqual(configuration.addressBarSourceID, "com.apple.keylayout.ABC")
        XCTAssertEqual(configuration.defaultSourceID, "com.apple.keylayout.ABC")
        XCTAssertEqual(configuration.ignored, ["com.apple.Safari"])
        XCTAssertEqual(configuration.sourceNames["com.apple.keylayout.ABC"], "ABC")
        XCTAssertFalse(configuration.restorePreviouslyUsed)
    }

    func testEmptySourceRulesAreSkipped() {
        let legacy = LegacyInputSourceSettings(rules: ["a": "", "b": "com.apple.keylayout.ABC"],
                                         siteRules: [LegacySiteRule(host: "", sourceID: "")])
        var dropped = 0
        let configuration = InputSourceConfiguration(legacy: legacy,
                                                     defaultSourceID: nil,
                                                     droppedFieldRuleCount: &dropped)
        XCTAssertEqual(configuration.apps.count, 1)
        XCTAssertTrue(configuration.browserRules.isEmpty)
        XCTAssertEqual(dropped, 0)
    }
}

@MainActor
final class InputSourceReconcilerReadFailureTests: XCTestCase {
    private let abc = InputSourceID(persistentID: "com.apple.keylayout.ABC")
    private let terminal = InputSourceContext.app(bundleID: "com.apple.Terminal")

    func testStartWithoutReadableSourceDoesNothing() {
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { nil },
            rule: { _ in nil },
            select: { _, _ in XCTFail("不应切源") },
            cache: { _, _ in XCTFail("不应写缓存") }
        ))
        reconciler.send(.start)
        XCTAssertNil(reconciler.snapshot)
    }

    func testContextWithRuleSelectsEvenIfActualCannotBeRead() {
        var selects: [InputSourceID] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { nil },
            rule: { _ in InputSourceResolution(target: self.abc, reason: .appRule) },
            select: { source, _ in selects.append(source) },
            cache: { _, _ in }
        ))
        reconciler.send(.contextChanged(terminal))
        XCTAssertEqual(selects, [abc])
        XCTAssertEqual(reconciler.snapshot?.source, abc)
    }

    func testContextWithoutRuleDoesNotInventState() {
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { nil },
            rule: { _ in nil },
            select: { _, _ in XCTFail("不应切源") },
            cache: { _, _ in XCTFail("不应写缓存") }
        ))
        reconciler.send(.contextChanged(terminal))
        XCTAssertNil(reconciler.snapshot)
    }
}
