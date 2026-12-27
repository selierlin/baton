import XCTest
@testable import BatonCore

@MainActor
final class InputSourceTemporarySelectionTests: XCTestCase {
    private let abc = InputSourceID(persistentID: "com.apple.keylayout.ABC")
    private let pinyin = InputSourceID(persistentID: "com.apple.inputmethod.SCIM.ITABC")

    func testHidesTemporaryBounceUntilFinished() {
        var selection = InputSourceTemporarySelection()
        let id = selection.begin(target: abc, temporary: pinyin)

        XCTAssertEqual(selection.sourceForReconciliation(pinyin), abc)
        XCTAssertEqual(selection.sourceForReconciliation(abc), abc)
        XCTAssertTrue(selection.isActive)

        selection.finish(id)
        XCTAssertEqual(selection.sourceForReconciliation(pinyin), pinyin)
        XCTAssertFalse(selection.isActive)
    }

    func testStaleFinishDoesNotClearNewSelection() {
        var selection = InputSourceTemporarySelection()
        _ = selection.begin(target: abc, temporary: pinyin)
        let second = selection.begin(target: pinyin, temporary: abc)

        let stale = UUID()
        selection.finish(stale)
        XCTAssertTrue(selection.isActive)
        XCTAssertEqual(selection.sourceForReconciliation(abc), pinyin)

        selection.finish(second)
        XCTAssertFalse(selection.isActive)
    }

    func testCancelRestoresRawReading() {
        var selection = InputSourceTemporarySelection()
        _ = selection.begin(target: abc, temporary: pinyin)
        selection.cancel()
        XCTAssertEqual(selection.sourceForReconciliation(pinyin), pinyin)
    }
}

@MainActor
final class InputSourceReconcilerTests: XCTestCase {
    private let abc = InputSourceID(persistentID: "com.apple.keylayout.ABC")
    private let pinyin = InputSourceID(persistentID: "com.apple.inputmethod.SCIM.ITABC")
    private let terminal = InputSourceContext.app(bundleID: "com.apple.Terminal")

    private func resolution(_ source: InputSourceID,
                            _ reason: InputSourceResolutionReason) -> InputSourceResolution {
        InputSourceResolution(target: source, reason: reason)
    }

    func testStartAdoptsActualSource() {
        var actual = abc
        var emitted: [InputSourceSnapshot] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { actual },
            rule: { _ in nil },
            select: { _, _ in },
            cache: { _, _ in }
        ))
        reconciler.onSnapshot = { emitted.append($0) }

        reconciler.send(.start)

        XCTAssertEqual(reconciler.snapshot?.source, abc)
        XCTAssertEqual(reconciler.snapshot?.context, nil)
        XCTAssertEqual(emitted.count, 1)
    }

    func testContextChangedSelectsRuleTargetAndCachesIt() {
        var actual = abc
        var selects: [InputSourceID] = []
        var caches: [String] = []
        var emitted: [InputSourceSnapshot] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { actual },
            rule: { _ in self.resolution(self.pinyin, .appRule) },
            select: { source, _ in
                selects.append(source)
                actual = source
            },
            cache: { _, source in caches.append(source.sourceID) }
        ))
        reconciler.onSnapshot = { emitted.append($0) }

        reconciler.send(.contextChanged(terminal))

        XCTAssertEqual(selects, [pinyin])
        XCTAssertEqual(caches, [pinyin.sourceID])
        XCTAssertEqual(reconciler.snapshot?.source, pinyin)
        XCTAssertEqual(emitted.last?.reason, .resolution(.appRule))
    }

    func testModeLevelActualDoesNotCauseSecondSwitch() {
        let modeLevel = InputSourceID(persistentID: "com.bytedance.inputmethod.doubaoime.pinyin::com.bytedance.inputmethod.doubaoime.pinyin")
        let legacy = InputSourceID(persistentID: "com.bytedance.inputmethod.doubaoime.pinyin")
        var selects = 0
        var emitted: [InputSourceSnapshot] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { modeLevel },
            rule: { _ in self.resolution(legacy, .cache) },
            select: { _, _ in selects += 1 },
            cache: { _, _ in }
        ))
        reconciler.onSnapshot = { emitted.append($0) }

        reconciler.send(.contextChanged(terminal))

        XCTAssertEqual(selects, 0)
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.source, modeLevel)
        XCTAssertEqual(emitted.first?.reason, .noChanges)
    }

    func testContextChangedWithoutSwitchDoesNotSelectAgain() {
        var selects = 0
        var caches: [InputSourceID] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { self.abc },
            rule: { _ in self.resolution(self.abc, .appRule) },
            select: { _, _ in selects += 1 },
            cache: { _, source in caches.append(source) }
        ))

        reconciler.send(.contextChanged(terminal))

        XCTAssertEqual(selects, 0)
        XCTAssertEqual(caches, [abc])
        XCTAssertEqual(reconciler.snapshot?.reason, .noChanges)
    }

    func testContextWithoutRuleAdoptsActualAndCaches() {
        var actual = pinyin
        var caches: [InputSourceID] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { actual },
            rule: { _ in nil },
            select: { _, _ in XCTFail("不应切源") },
            cache: { _, source in caches.append(source) }
        ))

        reconciler.send(.contextChanged(terminal))
        XCTAssertEqual(reconciler.snapshot?.source, pinyin)
        XCTAssertEqual(caches, [pinyin])
        XCTAssertEqual(reconciler.snapshot?.reason, .system)

        actual = abc
        reconciler.send(.contextChanged(terminal))
        XCTAssertEqual(reconciler.snapshot?.source, abc)
        XCTAssertEqual(reconciler.snapshot?.reason, .system)
        XCTAssertEqual(caches, [pinyin, abc])
    }

    func testSourceChangedSameAsStateIsIgnored() {
        var caches = 0
        var emitted = 0
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { self.abc },
            rule: { _ in self.resolution(self.abc, .appRule) },
            select: { _, _ in },
            cache: { _, _ in caches += 1 }
        ))
        reconciler.send(.contextChanged(terminal))
        caches = 0
        reconciler.onSnapshot = { _ in emitted += 1 }

        reconciler.send(.sourceChanged(abc))

        XCTAssertEqual(caches, 0)
        XCTAssertEqual(emitted, 0)
    }

    func testSourceChangedFromOutsideUpdatesStateAndCache() {
        var caches: [InputSourceID] = []
        var emitted: [InputSourceSnapshot] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { self.abc },
            rule: { _ in self.resolution(self.abc, .appRule) },
            select: { _, _ in },
            cache: { _, source in caches.append(source) }
        ))
        reconciler.send(.contextChanged(terminal))
        caches = []
        reconciler.onSnapshot = { emitted.append($0) }

        reconciler.send(.sourceChanged(pinyin))

        XCTAssertEqual(caches, [pinyin])
        XCTAssertEqual(reconciler.snapshot?.source, pinyin)
        XCTAssertEqual(reconciler.snapshot?.context, terminal)
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.reason, .system)
    }

    func testShortcutSelectsAndCaches() {
        var selects: [InputSourceID] = []
        var caches: [InputSourceID] = []
        var emitted: [InputSourceSnapshot] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { self.abc },
            rule: { _ in self.resolution(self.abc, .appRule) },
            select: { source, _ in selects.append(source) },
            cache: { _, source in caches.append(source) }
        ))
        reconciler.send(.contextChanged(terminal))
        selects = []
        caches = []
        reconciler.onSnapshot = { emitted.append($0) }

        reconciler.send(.switchByShortcut(pinyin))

        XCTAssertEqual(selects, [pinyin])
        XCTAssertEqual(caches, [pinyin])
        XCTAssertEqual(emitted.last?.reason, .shortcut)
    }

    func testRulesChangedReevaluatesCurrentContext() {
        var actual = abc
        var target = abc
        var selects: [InputSourceID] = []
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { actual },
            rule: { _ in self.resolution(target, .appRule) },
            select: { source, _ in
                selects.append(source)
                actual = source
            },
            cache: { _, _ in }
        ))
        reconciler.send(.contextChanged(terminal))
        XCTAssertTrue(selects.isEmpty)

        target = pinyin
        reconciler.send(.rulesChanged)

        XCTAssertEqual(selects, [pinyin])
        XCTAssertEqual(reconciler.snapshot?.source, pinyin)
    }

    func testRulesChangedWithoutContextIsIgnored() {
        var selects = 0
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { self.abc },
            rule: { _ in self.resolution(self.pinyin, .appRule) },
            select: { _, _ in selects += 1 },
            cache: { _, _ in }
        ))
        reconciler.send(.rulesChanged)
        XCTAssertEqual(selects, 0)
        XCTAssertNil(reconciler.snapshot)
    }

    func testDuplicateContextDoesNotEmitAgainButStillCaches() {
        var actual = abc
        var cacheCount = 0
        var emitted = 0
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { actual },
            rule: { _ in self.resolution(self.abc, .appRule) },
            select: { source, _ in actual = source },
            cache: { _, _ in cacheCount += 1 }
        ))
        reconciler.onSnapshot = { _ in emitted += 1 }

        reconciler.send(.contextChanged(terminal))
        reconciler.send(.contextChanged(terminal))

        XCTAssertEqual(emitted, 1)
        XCTAssertEqual(cacheCount, 2)
    }

    func testTemporaryBounceDoesNotPolluteCacheOrState() {
        var selection = InputSourceTemporarySelection()
        _ = selection.begin(target: abc, temporary: pinyin)
        var raw = pinyin
        var caches = 0
        var emitted = 0
        var selects = 0
        let reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { selection.sourceForReconciliation(raw) },
            rule: { _ in self.resolution(self.abc, .appRule) },
            select: { _, _ in selects += 1 },
            cache: { _, _ in caches += 1 }
        ))
        reconciler.send(.contextChanged(terminal))
        caches = 0
        reconciler.onSnapshot = { _ in emitted += 1 }

        // 心跳/通知在 bounce 期间读到临时源，屏蔽后仍是目标源
        reconciler.send(.sourceChanged(selection.sourceForReconciliation(raw)))

        XCTAssertEqual(caches, 0)
        XCTAssertEqual(emitted, 0)
        XCTAssertEqual(selects, 0)
        XCTAssertEqual(reconciler.snapshot?.source, abc)
    }

    func testReentrantActionIsSerializedAfterCurrentOne() {
        var actual = abc
        var emitted: [InputSourceSnapshot] = []
        var selects: [InputSourceID] = []
        var caches: [InputSourceID] = []
        var reconciler: InputSourceReconciler!
        reconciler = InputSourceReconciler(dependencies: .init(
            readActual: { actual },
            rule: { _ in self.resolution(self.pinyin, .appRule) },
            select: { source, _ in
                selects.append(source)
                actual = source
                // TIS 通知同步回调进来：必须排队到当前动作之后
                reconciler.send(.sourceChanged(source))
            },
            cache: { _, source in caches.append(source) }
        ))
        reconciler.onSnapshot = { emitted.append($0) }

        reconciler.send(.contextChanged(terminal))

        XCTAssertEqual(selects, [pinyin])
        XCTAssertEqual(caches, [pinyin])
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.source, pinyin)
        XCTAssertEqual(reconciler.snapshot?.reason, .resolution(.appRule))
    }
}
