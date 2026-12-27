# 输入法切换重构方案：复刻 Input Source Pro

> 状态：v0.3（2026-12-11，已按 v0.1 审阅批注修订；D1–D3 已确认）
> 范围：`Sources/BatonCore/InputSource/` + 设置页相关 UI
> 原则：只复刻行为与结构，不搬 ISP 的依赖（Combine / AXSwift / SnapKit / CoreData）
>
> 依据：
> - Input Source Pro 源码：`~/Projects/open_projects/InputSourcePro`
>   - 版本快照：commit `11e8664`，2026-10-12，GPL-3.0
>   - 输入法子系统约 **3.1k 行**（`Utilities/InputSource/*` + `AppKind.swift` + `PreferencesVM+AppKeyboardCache.swift` + `InputSourceVM.swift`）
>   - App 目标 18.5k 行 / 185 文件；含 Tests 全仓 24.9k 行
> - Baton 当前实现：工作区 `master`，含未提交的 Spotlight / 菜单栏改动
> - OpenViking：`20261110-03 输入法自动切换子系统`、`20261125-01 CJKV 修复`、`20261125-02 ISP 设计参考`、`20261203-01 Spotlight 限制与路径`
>
> **许可证约束（硬性）**：ISP 为 GPL-3.0，Baton 为 MIT。本方案只借鉴行为与结构；**不得复制** ISP 的源码、测试代码、注释或命名结构。文中所有「照 XX 实现」都应理解为「按行为规格重写」。

---

## 1. 结论先行

### 1.1 现在「不自如」的四个根因（按影响排序）

| # | 根因 | 证据 | 影响 |
|---|---|---|---|
| 1 | **每次切 CJKV 都无条件执行「bounce + 模拟快捷键」** | `InputSourceService · select / applyCJKVFix`：没有开关，只要目标是中文源且 AX 已授权就跑 | 一次切源变成「切目标 → 切 ABC → 100ms 后发快捷键」三次动作；OpenViking 实测该修复 17 次只有 4 次成功、13 次停在 ABC，净收益为负 |
| 2 | **切换后做 250ms / 1s 回读并补切** | `InputSourceService · settle / shouldRetry` | 与系统/输入法抢状态；补切与用户操作、场景变化交织，日志里反复 unsettled |
| 3 | **无「全局默认源」兜底，无记忆就不动** | `InputSourceResolver.target` 返回 nil；settings 无 defaultSource | 从 Terminal（ABC）切到没有记忆的 App，会把 ABC 带进去；这正是 ISP 用 `systemWideDefaultKeyboard` 兜底解决的场景 |
| 4 | **自创「App 输入框关键字规则」+ 120ms 焦点轮询 + 一批保持现状的启发式** | `InputSourceService · handleFocusContext / keepsCurrentSource / keepsSourceOutsideField`，以及 `inAddressBar / suppressMemory` | 复杂度和误判的主要来源；ISP 没有这一层，只做 App / 网站 / 地址栏 |

另外两个体验缺口不是 bug，但用户能感知：

- **没有切换指示器**：切完只变菜单栏图标，切失败或被弹回用户看不见。ISP 的「自如」很大一部分来自 HUD。
- **豆包「菜单栏中文却打英文」可能不是切源问题**：OpenViking 已确认豆包有自己内部的中/英状态（Shift 切换、全局共享），`TISSelectInputSource` 改不了。重构后这个边界仍存在，需要用诊断区分。

### 1.2 复刻的边界

复刻 ISP 的**行为与结构**，不照搬技术栈。ISP 用了 Combine、AXSwift、SnapKit、CoreData、KeyboardShortcuts、LaunchAtLogin、Sparkle；Baton 已选定 AppKit + AsyncStream + JSON。

- **复刻**：触发模型、上下文解析、规则模型、reducer 状态机、切换执行顺序、指示器行为。
- **保留 Baton 已有优势**：域名级网站规则、输入源失效迁移、`sourceNames`、持久化记忆、Spotlight 检测。
- **不复刻**：Caret helper（需要私有输入法插件与额外 helper）、标点服务、功能键模式、CoreData 存储、自动更新。

---

## 2. ISP 行为基线（从源码提炼）

| 层 | ISP 实现（文件 · 符号） | 行为 |
|---|---|---|
| **触发** | `ApplicationVM · watchApplicationChange` | `didActivateApplicationNotification` + `activeSpaceDidChangeNotification` +（增强模式）floating App 的 AX `windowCreated/uiElementDestroyed`；浏览器额外挂 `focusedUIElementChanged/titleChanged/windowCreated` |
| **状态心跳** | `InputSourceVM · init` + `SourceReconciliationCore · connectHeartbeat` | 每秒读一次当前输入源；与 TIS 通知合并成观察流。**不是**纯 AX 通知 |
| **上下文** | `AppKind · from` + `isSameAppOrWebsite` | 一次性解析：App + 浏览器 URL + 是否地址栏 + 焦点元素 + 命中规则；地址栏聚焦时 URL 变化不算换上下文 |
| **决策** | `PreferencesVM+AppKeyboardCache · getAppAutoSwitchKeyboard` | **缓存（若策略允许）> 地址栏 > 网站规则强制源 > App 规则强制源 > 全局默认源**。强制规则只决定默认值，缓存可以覆盖它 |
| **缓存** | 同文件 `cacheKeyboardFor` / `appNeedCacheKeyboard` | 只在「该 App 需要恢复上次」且「当前源 ≠ 该 App 默认源」时写入；否则删除缓存。网站规则可单独覆盖全局策略 |
| **状态机** | `SourceReconciliationCore · reduce` | 单一 reducer：`appChanged` / `inputSourceChanged` / `switchInputSourceByShortcut`；自己的切换靠 `TemporarySelection` 屏蔽读数，而不是时间窗 |
| **执行** | `InputSourceSwitcher · switchToTarget` / `TemporarySelection` | `TISSelectInputSource`；CJKV 修复可选：bounce + 模拟快捷键（ISP 默认）或临时输入窗口；合成事件打 `eventSourceUserData` 标记 |
| **反馈** | `IndicatorVM · activationEvent`、`IndicatorWindowController` | 源变化 / App 切换且源变化 / 快捷键触发时，在鼠标附近弹 HUD；可配位置、大小、内容、CapsLock、按 App/网站隐藏 |
| **可选** | `ShortcutTriggerManager`、`PunctuationService` | 单修饰键/组合键切指定源；强制英文标点 |

关键事实：ISP 默认 `isRestorePreviouslyUsedInputSource = false`、`isCJKVFixEnabled = false`、`CJKVFixStrategy.defaultStrategy = .previousInputSourceShortcut`。也就是说它**默认不记忆、不修复，每个 App 落到一个确定的源，一次 TIS 切换**——「自如」来自这个极简主路径，而不是更聪明的修补。

---

## 3. 现状差距与处置

| # | 差异 | 处置 |
|---|---|---|
| D1 | ISP 有全局默认源；Baton 没有 | **新增** `defaultSourceID`；无规则无缓存时兜底 |
| D2 | ISP 默认不记忆；Baton 记忆优先 | 保留记忆能力，但改为 ISP 的「显式开关 + 缓存策略」；升级迁移见 §9 |
| D3 | ISP 无输入框级规则；Baton 有且靠轮询 | **删除** App 输入框关键字规则、焦点轮询、`keeps*` 启发式、`fieldKey` |
| D4 | ISP 网站规则支持 DOMAIN-SUFFIX / DOMAIN / URL-REGEX；Baton 只有域名后缀 | 模型加 `type`，P1 支持 regex |
| D5 | ISP 缓存键含网站（`bundleId_host`）；Baton 只按 bundle | 缓存键改 `app:<bundleID>` / `site:<bundleID>|<host>` |
| D6 | ISP 用上下文去重；Baton 用通知 + 时间窗判断自己/用户 | 换 reducer，删除 `lastSelfSwitchAt/lastSelfTarget/lastExternalOverrideAt` |
| D7 | ISP 无切换后回读补切；Baton 有 | **删除** `settle`、`shouldRetry`、`userOverrideSinceLastSwitch` |
| D8 | ISP 默认 shortcut 修复且默认关闭；Baton 无条件 shortcut bounce | 修复默认关闭；开启时默认 **`.temporaryInputWindow`**（基于 2026-12-11 本机实测：干净 shortcut 路径 5/5 失败，且 ⌃Space 合成事件无响应）；shortcut 保留为运行时备选 |
| D9 | ISP 源码没有私有 API 路径；Baton 有 `PrivateInputSourceSelector` 主路径 | **降级为实验开关**，端到端验证通过前不默认启用（OpenViking 结论：未验证） |
| D10 | ISP 事件源含 Space 切换、floating App、AX 通知、1s 心跳；Baton 只有 didActivate + 按需轮询 | 新建 `InputSourceTriggers` 补齐 |
| D11 | ISP 对 floating App（Spotlight/Alfred/Raycast）统一建模；Baton 硬编码 Spotlight | 泛化为白名单 + `AXFocusedApplication`，**独立存储**（见 R2/R10 与 §9） |
| D12 | ISP 有 HUD；Baton 没有 | P1 新增指示器 |
| D13 | ISP 有修饰键快捷切源；Baton 没有 | P2 新增（可选） |
| D14 | ISP 的输入源身份是 `sourceID::inputModeID`；Baton 只有 sourceID | `InputSourceInfo` 加 `inputModeID` / `persistentID`；切换必须解析到 **mode 级 `TISInputSourceRef`**（见 R1） |
| D15 | Baton 的 160ms「输入框规则让位延迟」 | 随 D3 一并删除 |
| D16 | Baton 的 `ignored` 键 | 保留：忽略 = 不套规则、不缓存、不兜底 |

---

## 4. 目标架构（文件级）

```text title=Baton-InputSource-目标文件结构
Sources/BatonCore/InputSource/
├── InputSourceIdentity.swift     新   persistentID 解析/去重/兼容旧 sourceID
├── InputSourceCatalog.swift      改   TIS 薄封装：加 inputModeID、persistentID、全量列表
├── InputSourceContext.swift      新   AppKind 等价物：app/browser(host,url,addressBar)/floating
├── InputSourceRules.swift        改   数据模型：defaultSource、AppRule、BrowserRule、floatingApps
├── InputSourceResolver.swift     新   纯函数：context → (target, reason, shouldCache)
├── InputSourceCache.swift        新   App/网站缓存，持久化到 JSON；统一 cache 出口
├── InputSourceReconciler.swift   新   reducer + SerializedActionRelay（按行为重写）
├── InputSourceSwitcher.swift     新   执行层：TIS + TemporarySelection + CJKV 两策略
├── InputSourceTriggers.swift     新   didActivate / Space / AX / 1s 心跳 / 自身激活过滤
├── InputSourceService.swift      改   编排（薄），对外 API 不变
├── InputSourceIndicator.swift    新   HUD（P1）
└── InputSourceShortcutTrigger.swift 新 修饰键切源（P2）

删除：
├── PrivateInputSourceSelector.swift   → 移到 InputSourceSwitcher 内的实验开关（P3）
├── CJKVFix.swift                       → 并入 InputSourceSwitcher
├── BrowserFocus.swift                  → 拆为 ContextReader + Triggers
├── SiteRule.swift                      → 并入 InputSourceRules
└── SpotlightPanelWatcher.swift         → 并入 Context/Triggers 的 floating App 链路
```

核心接口：

```swift title=InputSourceReconciler.swift
@MainActor
struct Snapshot {
    let context: InputSourceContext?
    let source: InputSourceID
    let reason: Reason
}

enum Action {
    case start
    case contextChanged(InputSourceContext)
    case sourceChanged(InputSourceID)      // TIS 通知 / 心跳
    case switchByShortcut(InputSourceID)   // 快捷键
    case rulesChanged                       // 设置页改规则/默认源后重算
}

struct Dependencies {
    /// 必须返回「屏蔽 CJKV 临时 bounce 后」的源：
    /// 走 InputSourceSwitcher.reconciliationSource()，不得直接
    /// TISCopyCurrentKeyboardInputSource。
    let readActual: () -> InputSourceID

    let rule: (InputSourceContext) -> (InputSourceID, Reason)?
    let select: (InputSourceID, InputSourceContext?) -> Void
    /// 唯一的缓存写入口：内部按 R3 的 shouldCache 判定。
    let cache: (InputSourceContext, InputSourceID) -> Void
    let noChanges, system, shortcut: Reason
}
```

**线程约束（必须写进实现）**：

- 所有 action 统一 hop 到 `MainActor`，由 `SerializedActionRelay` 串行执行；reducer 不做任何跨线程回调。
- AX 读取在后台队列执行，结果回主线程后再产 action；目标 App 卡死时最多等 200ms。
- 心跳用 `Timer` 加到主 RunLoop `.common`，避免菜单/拖拽期间停摆。

`InputSourceService` 只保留：装配依赖、开关、导入导出、失效源迁移、对外查询。目标 < 300 行。

---

## 5. 行为规格（逐条实现，作为验收清单）

**R1 身份与 TIS 解析**：

- `persistentID = sourceID` 或 `sourceID::inputModeID`。
- 解析顺序：精确 persistentID → sourceID + modeID → 仅 modeID → 仅 sourceID（与 ISP `InputSource.resolvePersistedIdentifier` 一致，按行为重写）。
- **切换必须拿到 mode 级 `TISInputSourceRef`**：CJKV 源优先按 `inputModeID` 解析（枚举 `kTISPropertyInputModeID`），解析失败再按 `sourceID` 降级。只按 sourceID 会「切到同名 layout 但没切到 mode」。
- 匹配目标时：有 `inputModeID` 比 mode，否则比 sourceID。
- TIS 对象不长期持有：每次切换前重新枚举（输入源启停、系统升级后旧引用可能失效）；列表按 persistentID 去重。

**R2 决策优先级（完整有序表）**：

| 顺序 | 条件 | 目标 |
|---|---|---|
| 1 | App 在 `ignored` | 不干预 |
| 2 | context 是浮动 App 且 `floatingApps[bundleID]` 有值 | 该强制源 |
| 3 | 缓存命中且 `shouldCache` 成立 | 缓存源 |
| 4 | 地址栏聚焦且 `addressBarSourceID != nil` | 地址栏源 |
| 5 | 网站规则命中 | 规则源 |
| 6 | App 有 `forcedSourceID` | 强制源 |
| 7 | `defaultSourceID` 已配置 | 全局默认源 |
| 8 | 以上都没有 | 不干预（保持 actual） |

null 回落规则：

- 地址栏聚焦但 `addressBarSourceID == nil` → 跳过地址栏层，继续按网站规则 / App 规则 / 默认源。
- 网站规则命中但规则源为空 → 视为未命中。
- 浮动 App 无配置 → 不干预（不写缓存、不套默认源）。
- 全局默认源未配置 → 保持当前源。

**R3 缓存策略**（统一出口 `InputSourceCache.apply`）：

- 网站规则有 `restoreStrategy` 时以它为准；否则看全局 `restorePreviouslyUsed`。
- App 规则 `doRestore` / `doNotRestore` 可覆盖全局。
- 浮动 App 不参与缓存。
- 只有「需要缓存」且「当前源 ≠ 该 context 的默认/强制源」才写入；否则删除该键。
- **强制规则不等于不可覆盖**：缓存优先于强制源（ISP 行为）。Terminal 强制 ABC 后用户手动切中文，下次回 Terminal 会用缓存的中文；这是有意行为，需在设置页文案说明。

**R4 contextChanged（appChanged 等价）**：

1. 有规则：若 `actual == target` → 不切换、只 `cache`、reason = noChanges；否则 `select(target)`，状态直接写成 target。
2. 无规则：状态写成 actual，并 `cache(actual)`。

**R5 sourceChanged（通知 / 心跳）**：`source == state.source` 直接忽略；否则更新状态，并调用**同一个** `InputSourceCache.apply(context, source)`——不再有第二套无条件写入。不重新 select。

**R6 自己切换的吸收（TemporarySelection）**：

- 执行层维护 `TemporarySelection`：shortcut 策略开始时 `begin(target, temporary: bounceSource)`；结束（快捷键回调）时 `finish`；取消时 `cancel`。
- `Dependencies.readActual` 必须走 `InputSourceSwitcher.reconciliationSource()`：读数恰好等于临时 bounce 源时返回 target。
- TIS 通知与 1s 心跳**都**通过这个口子读源；这样 bounce 中间态不会被判成外部切换，也不会污染 `memory`。
- 临时窗口策略同样在窗口显示期间屏蔽（窗口抢焦点时读到的源仍是目标源的中间态，按同一入口处理）。

**R7 无变化不切**：target 等于当前源时绝不调用 `TISSelectInputSource`。

**R8 地址栏**：地址栏聚焦时取地址栏源；地址栏内 URL 变化不触发切换；离开地址栏回到网站/App 规则；地址栏的源不写入 App 缓存。

**R9 网站上下文**：URL 规则命中即用；同一网站内导航若目标源相同则不切；地址栏状态变化算上下文变化。

**R10 浮动 App 与自身激活过滤**：

- 白名单（Spotlight、campo、Alfred、Raycast、LaunchBar、1Password 等）+ 增强模式下的 `AXFocusedApplication`。
- 浮动 App 用独立规则 `floatingApps[bundleID]`：不写 `memory`、不参与 restore、不产生 `app:<floating>` 缓存键。
- 面板关闭后按原 App 的 context 重新决策；面板打开时若没有配置则不干预。
- **Baton 自身 bundleID 的激活事件一律丢弃**；临时窗口关闭后 0.5s 内的激活事件同样丢弃（`isTemporaryInputWindowApplicationActivation` 语义）。否则会形成「切源 → 自己激活 → 按 Baton 规则再切 → 还原 → 再触发」的自激链。

**R11 两级去重**：

- App 级：激活流先按 `NSRunningApplication` 去重；换 App 时取消旧 App 的 AX 订阅（`flatMapLatest` 语义）。
- context 级：再按「同 App + 同网站 + 同地址栏状态」去重。
- 同一 App 的多个通知（didActivate + Space + AX）只允许触发一次决策。

**R12 心跳**：1s 读一次当前源（经 R6 屏蔽口），与 TIS 通知共同产生 `sourceChanged`；用于补漏和检测外部切换。读源失败不产 action。

**R13 权限降级**：无辅助功能时只做 App 级（didActivate + 心跳），不读 AX、不做地址栏/网站/floating；无输入监控不影响切源。

**R14 失败不重试**：切换只做一次；CJKV 修复内部不做「再 TIS 一次」的重复动作（见 §6）。失败只记录，不自动补切。

**R15 配置变更**：设置页改 App 规则 / 网站规则 / 默认源 / 缓存策略后，用当前 context 重新决策一次；必要时立即 select。不能要求用户「切走再切回来」才生效。

**R16 浏览器引导**：

- 浏览器激活后，先以 1s 间隔重试读取 `focusedUIElement`，读到后再挂 `focusedUIElementChanged / titleChanged`。
- 未读到 URL 时：不套网站规则、不写 `memory`、不把 `.unknown` 当成「无规则」缓存。
- `windowCreated` 只用于浮动 App 监听，不进入浏览器焦点链（避免地址栏/窗口事件干扰）。

---

## 6. 切换执行规格

**前置门**：CJKV 修复只在 **`cjkvFixEnabled` 开启 + 辅助功能已授权 + 非浮动 App（仅临时窗口策略）** 时执行。Baton 没有 ISP 的「增强模式」概念，用系统权限代替；默认策略 `.temporaryInputWindow`（实测依据见 §12）。

```swift title=InputSourceSwitcher.swift
static func switchTo(_ target: InputSourceID,
                     context: InputSourceContext?,
                     strategy: CJKVFixStrategy?)
```

1. `cancelPendingWorkItems()` 的完整语义（缺一不可）：
   - `temporarySelection.cancel()`
   - `syntheticEventEndTime = 0`
   - `closeTemporaryInputWindow(restorePreviousApplication: true)`
   - 取消所有待执行 work item
2. 目标不是 CJKV，或修复未开启 → `TISSelectInputSource`（mode 级引用）。
3. **shortcut 策略**：`temporarySelection.begin(target, temporary: nonCJKV)` → TIS 目标 → TIS 非 CJKV → 100ms 后发系统「选择上一个输入法」快捷键 → 200ms 先查一次；未落定则**保持屏蔽**到 1s 再读一次（只读、不重试）。落定则删失败记录；仍不匹配才记 `status=failedDeferred`。合成事件打 `eventSourceUserData` 标记，0.35s 内快捷键/修饰键监听忽略。实测豆包在 200ms 时仍停在 bounce 源，约 1s 才真正接管。
4. **临时窗口策略**：TIS 目标 → 显示 3×3 透明窗口（`.screenSaver`、不可交互）并激活 → 80ms 后关闭；关闭时**只有 `frontmostApplication` 仍是 Baton 自己**才 `activate` 回原 App，否则只关窗。130ms 后校验一次，不匹配只记录失败，**不再重复 TIS**。
5. 两种策略是**运行时可切换**（设置项 / 诊断开关），不是编译期二选一。
6. 私有 `PrivateInputSourceSelector` 仅保留在 `BATON_INPUT_DIRECT=1` 实验开关下，端到端验证通过前不默认启用。理由：ISP 没有这条路；OpenViking 记录其端到端效果未验证；当前它还会与 bounce 叠加成多段切换。

---

## 7. 指示器（P1）

- 窗口：无边框、不激活、`ignoresMouseEvents`、`orderFront`。
- 位置：鼠标附近（默认）→ 窗口角落 → 屏幕角落；多屏钳制。
- 内容：图标 / 名称 / 两者；大小三档；深/浅色；可选显示 CapsLock。
- 触发：`inputSourceChanged`、`contextChanged` 且源变化、快捷键触发、CJKV 失败降级（显示实际源）。
- 不触发：无变化、无权限、被 App/网站规则 `hideIndicator` 排除、屏幕锁定/休眠。
- 不实现 ISP 的「光标处指示器」（CaretHelper 需要私有输入法插件与额外 helper，超出本次范围）。预计 150–250 行。

---

## 8. 快捷键（P2，可选）

按 `ShortcutTriggerManager` 的行为重写（不复制代码）：单修饰键（单击/双击）或修饰键组合 → 指定输入源/输入源组轮换。需要：

- `flagsChanged` 全局/本地监听 + 键盘 `listenOnly` tap（与 EventHub 的滚动 tap 分开）；
- 「其他键 200ms 内按过」作废、按住超过 0.8s 作废、松开时触发；
- 过滤自己合成的 CJKV 事件。

预计 300–400 行，建议 P2 再做。

---

## 9. 数据模型与迁移

JSON v2（仍用现有 `input-source.json`，不引入 CoreData）：

```json title=input-source-v2.json
{
  "version": 2,
  "enabled": true,
  "defaultSourceID": "com.apple.keylayout.ABC",
  "restorePreviouslyUsed": true,
  "addressBarSourceID": null,
  "apps": {
    "com.apple.Terminal": {
      "forcedSourceID": "com.apple.keylayout.ABC",
      "restore": "inherit",
      "hideIndicator": false
    }
  },
  "floatingApps": {
    "com.apple.Spotlight": "com.apple.keylayout.ABC"
  },
  "browserRules": [
    {
      "type": "domainSuffix",
      "value": "github.com",
      "sourceID": "com.apple.keylayout.ABC",
      "restore": "default",
      "hideIndicator": false,
      "disabled": false
    }
  ],
  "memory": {
    "app:com.tencent.xinWeChat": "com.bytedance.inputmethod.doubaoime.pinyin",
    "site:com.google.Chrome|github.com": "com.apple.keylayout.ABC"
  },
  "sourceNames": {},
  "cjkvFixEnabled": false,
  "cjkvFixStrategy": "temporaryInputWindow"
}
```

迁移（启动时执行一次，幂等）：

| 旧字段 | 新位置 |
|---|---|
| `rules[bundleID]` | `apps[bundleID].forcedSourceID` |
| `memory[bundleID]` | `memory[app:<bundleID>]` |
| `siteRules[app == nil].host` | `browserRules[]`（domainSuffix） |
| `siteRules[app != nil]` | **丢弃**，并在迁移日志列出条数 |
| `addressBarSourceID` | 同名保留 |
| `spotlightSourceID` | `floatingApps["com.apple.Spotlight"]`（不进 `apps`、不写 memory） |
| `ignored` | 保留 |
| `switchDelayMs` | **删除**（不保留延迟配置） |
| `sourceNames` / 失效迁移 | 保留 |
| `cjkvFixEnabled` / `cjkvFixStrategy` | 新增，默认 `false` / `temporaryInputWindow` |

迁移安全：

- 覆盖写之前先生成 `input-source.v1.bak.json`；v2 解析器忽略未知字段，保证旧版本降级时至少有备份可恢复。
- 迁移日志一次性写出：迁移了多少 App/网站规则、丢弃了多少输入框规则、默认源选了谁。
- **默认源不取「迁移瞬间的当前源」**：默认取第一个 ASCII-capable 的拉丁源（通常是 ABC）；若系统里没有，则取当前源，并在设置页提示用户确认。避免迁移时正在用中文输入法，把中文固化成全局默认。
- `restorePreviouslyUsed` 默认取 `true`（D1 已确认），以延续 Baton 用户已有的记忆习惯。

---

## 10. 落地步骤

| 阶段 | 内容 | 验证 |
|---|---|---|
| P0-0 | 用现版本建立切换基线 | 固定场景（Chrome 地址栏、Terminal、微信、Spotlight）各 50 次，记录「一次到位 / 停在 ABC / 多段切换 / 用户可感知延迟」 |
| P0-1 | Identity / Context / Rules 模型 + 纯 resolver | `swift test`；按行为规格重写 reducer/context 用例（不复制 ISP 测试代码） |
| P0-2 | Reconciler（reducer + relay + TemporarySelection 屏蔽） | 覆盖 R4–R7、R11、R15；心跳读到 bounce 源时不改变 state/memory |
| P0-3 | Triggers（didActivate / Space / 1s 心跳 / AX / 自身激活过滤） | `--input-source-probe` 打印 action 序列；切 App/切 Space 各 20 次无重复切换；改规则后当前 App 立即按新规则切换 |
| P0-4 | Switcher（mode 级 TIS + 两策略 + 取消 + 合成标记），删除 settle/retry/无条件 CJKV fix | 与 P0-0 同场景各 50 次；目标：**≥95% 一次到位、0 次停在 ABC、无多段切换**；两种 CJKV 策略 A/B 后定默认 |
| P0-5 | 切换默认路径、迁移旧配置、删除旧代码与测试 | 全量 `swift test`；旧配置导入后规则/记忆条数一致；`v1.bak.json` 存在 |
| P1 | 指示器 HUD | 位置/隐藏/多屏手工矩阵 |
| P2 | 修饰键快捷键 | 与滚动 tap 共存测试 |
| P3 | 私有 IPC 实验开关 | 端到端验证后再决定去留 |

每个阶段都保持可运行；P0-5 之前旧功能是 fallback，不会出现半成品。

---

## 11. 测试计划

- **测试来源**：**按行为规格重写**用例，只表达「输入 context/action → 期望状态/选择序列」，不复制 ISP 的测试代码、注释、命名结构。ISP 为 GPL-3.0，Baton 为 MIT，直接搬运会构成衍生作品。
- **按行为重写的覆盖点**：
  - reducer 全部分支（R4–R7）；
  - 同 App/同网站/地址栏去重（R11）；
  - 网站规则三种类型（R9）；
  - CJKV bounce 期间状态不被污染（R6）；
  - 浮动 App 独立上下文与还原（R10）；
  - 配置变更立即重算（R15）。
- **改写 Baton 现有测试**：`InputSourceTests.swift` 里 resolver 相关 11 条可直接改签名保留；`shouldRetry` 5 条随功能删除；存储/迁移测试保留并补 v2。
- **手工矩阵**：Chrome 地址栏 ⇄ 网页输入框；同一网站两标签；Terminal / 微信 / 钉钉；Spotlight 开合；Cmd+Tab 与切 Space；快速连续切 10 次；豆包 + ABC + 搜狗；无辅助功能；锁屏/休眠唤醒。
- **诊断**：沿用 `ActionLog` 的 `input.*` 分类，新增 `input.reconcile`（action/reason）与 `input.switch`（target/strategy/status），一次切换只留一条主记录。

---

## 12. 风险与已定决策

### 风险

1. 豆包「菜单栏中文、打字英文」可能是 IME 内部状态，重构无法消除；需要用诊断区分，避免又去改切换逻辑。
2. 临时窗口法会短暂抢焦点（80ms），在部分 App 上可能丢首字符；需要实测并保留 shortcut 策略。
3. `activeSpaceDidChange` 触发频率高，需要按 context 去重，否则切 Space 会重复切源。
4. 升级迁移丢输入框规则，用户可能感知到「钉钉搜索框不再自动切英文」——迁移日志必须明确列出。
5. **许可证边界**：任何 ISP 源码 / 测试的逐行搬运都会把 MIT 的 Baton 拖成 GPL 衍生作品；代码评审时需检查。

### 已定决策（2026-12-11）

- **D1 记忆默认值**：迁移后 `restorePreviouslyUsed` 默认 **`true`**，延续现有习惯；全局默认源取第一个 ASCII-capable 的拉丁源（通常是 ABC）。
- **D2 输入框规则**：**直接删除**，不保留只读兼容区；迁移日志列出丢弃条数。
- **D3 切换延迟**：**删除 `switchDelayMs`**，不保留固定延迟。
- **缓存 vs 强制规则（2026-12-11 定）**：接受 ISP 语义，**缓存可以覆盖强制源**；设置页文案把「强制输入法」改为「默认输入法（手动切换后会记住）」。
- **迁移未知字段（2026-12-11 定）**：不做字段级透传；以 `input-source.v1.bak.json` 作为降级兜底。
- **CJKV 默认策略（2026-12-11 实测后调整）**：默认 **`.temporaryInputWindow`**，与 ISP 出厂默认不一致，理由是本机隔离实验（macOS 15.7.3，豆包输入法）：
  - 环境 macOS 15.7.7（24G720）；干净链路「TIS 豆包 → TIS ABC → 100ms → ⌃Space」跑 5 轮，**5/5 停在 ABC**；
  - 额外探针：在豆包、ABC 两种状态下各发一次 ⌃Space，**当前源均无变化**，说明该快捷键在本机没有被系统处理（很可能被豆包占用），不是概率问题；
  - 本实验只读全局选中源，未验证目标 App 的输入上下文；`.temporaryInputWindow` 的端到端效果仍需 P0-4 在真实 App 里补测。

---

## 13. 实现进度（2026-12-11）

> 本段是执行记录，不是设计承诺；与正文冲突时以代码与实测为准。

| 阶段 | 状态 | 落地文件 |
|---|---|---|
| P0-1 Identity / Context / Rules / 纯 resolver | ✅ | `InputSourceIdentity.swift`、`InputSourceContext.swift`、`InputSourceRules.swift`、`InputSourceResolver.swift`、`InputSourceMigration.swift` |
| P0-2 Reconciler + relay + TemporarySelection | ✅ | `InputSourceReconciler.swift`、`InputSourceTemporarySelection.swift` |
| P0-3 Triggers + 探针 | ✅（纯逻辑） | `InputSourceTriggers.swift`、`BatonApp --input-source-probe` |
| P0-4 Switcher | ✅ 真机验收通过 | `InputSourceSwitcher.swift`、`InputSourceCatalog` 增加 mode 级解析 |
| P0-5 切默认路径 / 删旧代码 / 设置页 | ✅ | `InputSourceService` 改为 v2 facade；删除 `SiteRule`、`InputSourceRules`、`PrivateInputSourceSelector`；设置页只剩网站规则 |
| P1 HUD / P2 快捷键 / P3 私有 IPC | 未开始 | — |

已完成部分的验证：

- `swift build` 通过；`swift test` **556 个用例全通过**（P0-5 删除了旧链路的 48 个用例）。
- 探针只观察、不写配置；缓存仅放内存。

真机验收（2026-12-11，macOS 15.7.7，用 `--input-source-probe` + 脚本自动切换 Finder/终端/Chrome/微信/Space）：

| 场景 | 结果 |
|---|---|
| App 记忆（微信、Finder、Chrome） | ✅ 正确选中缓存源；源与默认相同时回落 `defaultSource` |
| 地址栏 | ✅ 切到地址栏源，`reason=addressBar` |
| 网站规则（`selier-air-cc.linliang.top`） | ✅ 从地址栏回正文后切到 Doubao，`reason=browserRule` |
| 无变化 / Space | ✅ 同 App 同源只出 `noChanges`，不重复 `TISSelectInputSource` |
| 普通非 CJKV 切换 | ✅ 5 次全部 `now == target`，无失败 |
| CJKV 临时窗口 | ✅ 4/4 成功（`finish actual` 与 target 一致） |
| CJKV shortcut | ⚠️ 3 次里 2 次约 1s 内落定，1 次仍失败；故保留为备选，默认仍是临时窗口 |

真机验收发现并修掉的问题：

- 旧配置只存 sourceID、系统读回 `sourceID::modeID`，严格比较导致每次切换后多一次 `reason=system`。改为 R1 的 `matches()` 语义。
- TIS 通知可能晚于 select 到达，普通切换会先读回旧源并写一次错误缓存。普通切换也加 200ms `TemporarySelection` 屏蔽。
- 浏览器地址栏 ↔ 正文迁移时会短暂读到 `unknown`，曾被当成 App 上下文造成一次上下文抖动。有权限时把 `unknown` 视为中间态并等待下一次 tick。

与正文的偏差：

- P0-5 已删除旧文件，`InputSourceRules` / `InputSourceResolver` 改回正文名字。
- `BrowserContextReader` 目前只给 host，不给完整 URL，所以 P0-3 的浏览器上下文 `url == nil`，`urlRegex` 规则要等补齐 URL 读取后才生效。
- 浮动 App 目前只接了 Spotlight；Alfred / Raycast 等仍走普通激活链，后续再泛化。

---

## 附：ISP 版本快照

| 项 | 值 |
|---|---|
| 仓库 | `github.com/runjuu/InputSourcePro` |
| commit | `11e8664` |
| 日期 | 2026-10-12 |
| 许可证 | GPL-3.0 |
| 输入法子系统 | 约 3.1k 行 |
| App 目标 | 18.5k 行 / 185 文件 |
| 全仓（含 Tests） | 24.9k 行 |

正文中的实现引用均使用「文件 · 符号名」，行号仅作辅助；升级 ISP 快照后应重新核对行为，而不是照行号搬运。

---

## 审阅批注（v0.1，保留原样供对照）

### WorkBuddy

> [!CAUTION] **§5 R6 + R12：1s 心跳会把 CJKV bounce 的中间态写进状态和记忆。**
> R6 声称「先写目标再执行 TIS，通知回来命中 R5 第一条，不需要时间窗」。但心跳是独立读 `readActual()` 的，不能像 TIS 通知那样被「先写目标」吸收。§6 的 `.previousInputSourceShortcut` 策略执行期间实际源会先变成非 CJKV（ABC），如果此刻正好落在 1s 心跳上，会触发 `sourceChanged(ABC)` → 同时污染 `state.source` 和 `memory`（R5 还会缓存它）。这正是要移植的 `CJKVSourceReconciliationTests` 在防的问题，但正文没有给出机制。建议：Reconciler 增加 `switchInFlight` 标志，整个修复流程（含 bounce/临时窗口/回退）期间忽略心跳产生的 `sourceChanged`；或让 Triggers 在切换期间暂停心跳。否则 R6 的「不需要时间窗」不成立。

> [!WARNING] **§5 R5 与 R3 冲突：sourceChanged 无条件缓存。**
> R3 规定只有「该 App 需要恢复」且「当前源 ≠ 默认/强制源」才写缓存，否则删除该键；R5 却写成「更新状态并缓存到当前 context」，没有 `shouldCache` 判定。在强制规则的 App（如 Terminal 强制 ABC）里用户手动切到中文，就会把中文写进 `memory[app:com.apple.Terminal]`。虽然 R2 里 App 规则优先于缓存，决策结果不变，但记忆会变脏，后续用户取消强制规则时行为会莫名。建议 R5 复用 R3 的同一个 `shouldCache` 判定，并在接口上把「缓存」做成 Resolver/Cache 的统一出口，而不是两条写入路径。

> [!WARNING] **§3 D11 / §5 R10 / §9 迁移三处对浮动 App（Spotlight）的处理互相矛盾。**
> D11 要求把 Spotlight 泛化成白名单 + `AXFocusedApplication` 的 floating 链路；R10 又要求「面板关闭后回到原 App 的源」；但迁移表把 `spotlightSourceID` 落成 `apps["com.apple.Spotlight"].forcedSourceID`。一旦 Spotlight 进入 `apps`，它就会走 App 缓存/记忆与全局 `restorePreviouslyUsed`，这跟 R10 的「浮动面板不改变原 App 上下文」直接冲突，也会在 `memory` 里留下 `app:com.apple.Spotlight` 脏键。建议：浮动 App 用独立字段（如 `floatingApps: { bundleID: forcedSourceID }`），不进 `apps`、不写 `memory`、不参与 restore 策略；迁移表相应改成落到 `floatingApps`。

> [!IMPORTANT] **§5 R2 优先级表不完整，且 R8 的 null 分支未定义。**
> R2 列了「忽略 > 地址栏 > 网站 > App 强制 > App 缓存 > 全局默认 > 不干预」，但没有浮动 App 这一层，也没写「地址栏源为 null」时怎么办（此时地址栏聚焦是走网站规则、还是保持当前源？）。这两点是实现 resolver 时必然要落代码的判定，建议在 R2 补成一张完整的有序表，并明确每种 context 的 null 回落。

> [!WARNING] **§6 临时输入窗口法的失败语义缺失，且「再 TIS 一次」是重复失败动作。**
> 步骤 3 说「130ms 后校验一次，不匹配再 TIS 一次」——但第一次 TIS 已经执行过，第二次调用大概率得到同样结果，对 `temporaryInputWindow` 尤其如此（窗口都没能让系统切换，重试一次也不会）。同时 R14「失败不重试」在这里被绕过。建议：明确临时窗口策略失败后的可观测语义（比如 HUD 显示实际源而非目标源，或打 `input.switch status=failedDeferred`），并说明这两种 CJKV 策略是运行时可回退（设置项/诊断开关），不是编译期二选一。

> [!WARNING] **§6 临时窗口 80ms 内用户切换 App，会把焦点抢回错误的应用。**
> `cancelPendingWorkItems()` 的语义只写了「取消未执行回调、清临时窗口状态」，但关闭窗口那一步通常要「还原前一个 App」。如果用户在这 80ms 内 Cmd+Tab 走了，还原逻辑会把焦点从用户当前 App 抢回旧的。建议明确：关闭临时窗口时只有 `NSWorkspace.frontmostApplication` 仍是 Baton 自己时才 `activate` 回原 App，否则只关窗不激活。

> [!TIP] **§9 迁移缺备份/回滚，且与 D1、D2 两个待决策自相矛盾。**
> 1）覆盖写 `input-source.json` 前应先生成 `input-source.v1.bak.json`，并让 v2 解析器保留未知字段，避免用户降级到旧版本时配置被清空。2）正文「升级默认值」已经把 `restorePreviouslyUsed = true` 写死，但 D1 还挂着「推荐 true / 可选 false」，建议写成「默认取 true（待 D1 确认）」避免误读。3）迁移表明确「`siteRules[app != nil]` 直接丢弃」，而 D2 把「只读兼容、保留」列为可选项；若选保留，迁移必须落到不可编辑的兼容区并保住数据。三处需统一口径。

> [!TIP] **§3 D14：`persistentID = sourceID::inputModeID` 缺实现要点，这是最容易踩坑的一步。**
> `TISSelectInputSource` 收的是 `TISInputSourceRef`；带 input mode 的「输入源」在选择时必须用 mode 对象本身（通常是 `TISCopyCurrentKeyboardInputSource` 之外通过 `kTISPropertyInputModeID` 枚举到的那一个），而不是 layout 的 source。建议在 R1 / §6 注明：persistentID → `TISInputSourceRef` 的解析与缓存方式（mode 对象生命周期、`kTISPropertyInputModeID` / `kTISPropertyInputSourceID` 的读取、失效后重新枚举），否则 Identity 层写出来会「切到同名 layout 但没切到 mode」。

> [!TIP] **§10 P0-4 的验收没有基线也没有阈值。**
> 「50 次来回切，统计一次到位率」缺少现状基线与目标值，结论无法判定。建议：先在 P0-4 前用现版本测一次基线（OpenViking 已有 17 次 4 成功的数据，但那是特定场景），再规定目标，例如「50 次 ≥ 95% 且 0 次停在 ABC」。否则这个阶段做完只能凭感觉说「好多了」。

> [!NOTE] **§11 移植 ISP 测试前确认许可证。**
> 直接搬运测试代码/用例结构属于衍生作品，先确认 Input Source Pro 的许可证与 Baton 的分发方式是否兼容（若是 GPL，闭源分发会有牵连）。至少建议按行为描述重写，而不是复制粘贴测试文件。

> [!NOTE] **§9 `defaultSourceID = 首次启动取当前源` 存在固化偏差。**
> 迁移瞬间若用户正在用中文输入法，全局默认源就被固化成中文，Terminal、JetBrains 这类无规则 App 会继承中文，用户会觉得「怎么还不如以前」。建议首次迁移取第一个拉丁/ABC 源，或在设置页首次引导时让用户确认全局默认源。

> [!NOTE] **§4 / §5 缺线程模型说明。**
> `SerializedActionRelay` 跑在哪个队列、AX 通知与 TIS 回调是否需要在主线程、心跳 Timer 的 runloop 归属，正文都没写。这一层是竞态类 bug 的高发区（尤其是上面的心跳污染问题）。建议明确：所有 action 统一 hop 到 MainActor/主队列串行执行，并写进 §4 的 Reconciler 接口约束。

### dsh · `86c4eb92-95eb-42f3-9235-5ce274b33f51`

本次批注的每条都对着 ISP 源码复核过（`~/Projects/open_projects/InputSourcePro`，185 个 Swift 文件 / 24857 行）。抽查了正文里 4 处 `file:line`（`SourceReconciliationCore.swift:152-184`、`InputSourceSwitcher.swift:193-264`、`AppKind.swift:140-177`、`InputSource.swift:137-164`）以及两个默认值（`isRestorePreviouslyUsedInputSource = false` @ `PreferencesVM.swift:399`、`isCJKVFixEnabled` 默认关），**均对得上**。下面只列对不上的、以及正文把机制写漏了会直接导致返工的部分。

> [!CAUTION] **§5 R6 / §6 漏掉 ISP 的「切换期间读数屏蔽」整层——R6 的「不需要时间窗」在源码里不是靠先写状态，而是靠 `TemporarySelection`。**
> ISP 有一个 `InputSourceSwitcher.TemporarySelection<Source>`（`InputSourceSwitcher.swift:7-26`），shortcut 策略执行时 `begin(target:temporary:)`（`:249`）登记「目标 / 临时 bounce 源」，`finish` 在快捷键回调里收尾（`:258`）；而**所有供 Reconciler 读当前源的入口都只有一个**：`inputSourceForReconciliation()`（`:118-122`），它把「读数恰好等于临时源」替换成 target。心跳和 TIS 通知都走这个口子——`InputSourceVM.swift:30-31`（`readActual: { InputSourceSwitcher.inputSourceForReconciliation() }`）与 `:44-51`（1s `Timer.interval`）。正文 §5 R6 只写了「先写目标状态」，§6 完全没提 begin/finish。后果就是上一条批注说的心跳污染：bounce 出去那 100ms 里 `readActual()` 读到 ABC，R5 判定为外部变化，既改 `state.source` 又写 `memory`。修法不是自创 `switchInFlight` 标志，而是照搬 `TemporarySelection`（有 `CJKVSourceReconciliationTests` 守这条）。**要求**：§4 `Dependencies.readActual` 明确注明「必须返回屏蔽后的源，不得直接 `TISCopyCurrentKeyboardInputSource`」；§6 两个策略各自写明 begin/finish 时机与 `cancelPendingWorkItems` 里的 `temporarySelection.cancel()`。

> [!CAUTION] **§6 临时窗口策略缺「自身激活过滤」，照正文实现会形成自激链。**
> 隐藏窗口 `makeKeyAndOrderFront` + `NSApp.activate`，会让 **Baton 自己**成为 frontmost，于是 `didActivateApplicationNotification` 带着 Baton 的 bundleID 进来。ISP 用三重保护挡住：`temporaryInputWindowActivationSuppressionDuration = 0.5`（`:66`）、`isTemporaryInputWindowApplicationActivation(_:)`（`:70-79`）、以及在触发链上 `.filter { !InputSourceSwitcher.isTemporaryInputWindowApplicationActivation(app) }`（`ApplicationVM.swift:64-67`，规则变更链 `:103-105` 同样过滤）。正文 §4 `InputSourceTriggers`、§5 R10 都没有这条过滤规则，`R11` 的 context 去重也拦不住（context 真的变成了 Baton）。链路会长成：切源 → 自己激活 → `appChanged(Baton)` → 按 Baton 的规则再切一次 → 还原原 App → 再触发。**要求**：在 R10 / Triggers 里显式写「Baton 自身 bundleID 及临时窗口关闭后 0.5s 内的激活事件一律丢弃」。

> [!IMPORTANT] **§2 决策优先级与 ISP 实际代码顺序相反：缓存排在强制规则之前。**
> `PreferencesVM+AppKeyboardCache.swift:64-85`：`getAppAutoSwitchKeyboard` 先 `getAppCachedKeyboard`（受 `appNeedCacheKeyboard` 约束），命中就返回 `.cached`；未命中才 `getAppDefaultKeyboard`——而后者内部顺序是 地址栏 > 网站规则 `forcedKeyboard` > App 规则 `forcedKeyboard ?? systemWideDefaultKeyboard`（`:86-101`）。也就是说真实次序是 **缓存 > 地址栏 > 网站规则 > App 规则 > 全局默认**，正文 §2 表和 §5 R2 写的是「网站规则 > App 强制源 > App 缓存」。差别在「有强制规则的 App 里用户手动换过源」这个场景：ISP 会让缓存赢（强制规则只决定默认值，缓存可以覆盖），正文会强制切回。**要求**：二者取一——(a) 照抄 ISP 顺序并在 R3 里说明「强制规则 ≠ 不可覆盖」；(b) 明确这是有意偏差，给出理由 + 一条对应用例。别让它悬着，R4 的分支顺序就是照着 R2 落代码的。

> [!IMPORTANT] **§3 D8 / §6.3 的「推荐默认策略」与 ISP 相反；且 CJKV 修复的真实前置条件漏了两项。**
> `CJKVFixStrategy.defaultStrategy = .previousInputSourceShortcut`（`PreferencesVM.swift:141`）——ISP 出厂默认是 shortcut，不是临时窗口（temporaryInputWindow 的注释标着 `Adapted from github.com/laishulu/macism`）。正文把 `.temporaryInputWindow` 定为推荐默认，与 §2 结尾「ISP 的自如来自极简主路径」的自述不在一条线上，而且临时窗口正是「抢焦点丢首字符」风险的来源。另外策略不是「CJKV 且开关打开」就能跑：`activeCJKVFixStrategy(for:)`（`PreferencesVM.swift:692-706`）要求 **`isEnhancedModeEnabled`** 打开、`isCJKVFixEnabled` 打开，且策略为 `.temporaryInputWindow` 时**浮动 App 直接返回 nil**（不给修）。正文 §6 这两个前置条件都没写，实现时会把修复开到比 ISP 宽得多的地方。**要求**：默认值跟 ISP 一致（或给出你实测过的数据来支撑换默认）；§6 补成「增强模式 + 修复开关 + 非浮动（临时窗口策略）」三段门。

> [!IMPORTANT] **§5 R1 / §3 D14：`persistentID` 到 `TISInputSourceRef` 之间缺 mode 级选择入口，这是 D14 最容易踩空的一步。**
> ISP 有**三个**并列入口：`switchToInputSource(sourceID:)`（`:127-147`，按 sourceID 解析，mode 取 TIS 返回的那个）、`switchToInputMode(modeID:)`（`:149-171`，按 `resolveInputSourceByModeID` 解析）、`switchToInputSource(_ inputSource:)`（`:173-186`）。CJKV 源走的是 mode 入口：`switchToTarget` 里 `if inputSource.isCJKVR, let modeID = inputSource.inputModeID { switchToInputMode(modeID:) }`（`:180-187`）。匹配也按 mode：`SwitchTarget.matches(_:)` 在 `inputModeID != nil` 时比 `inputSource.inputModeID`，否则比 `id`（`:44-58`）。只按 sourceID 解析会拿到系统随手返回的某个 mode，表现为「切到同名输入法但没切到那个模式」。**要求**：R1 写成「persistentID 优先解析到 mode 级 `TISInputSourceRef`，mode 解析失败再逐级降级」，并在 §6 注明 mode 对象的生命周期与失效后重新枚举的策略。

> [!IMPORTANT] **§10 P0-1 / §11「移植 ISP 测试」：ISP 是 GPL-3.0，这条要按硬约束处理，不是「建议确认」。**
> `LICENSE` 头即 `GNU GENERAL PUBLIC LICENSE Version 3`。§11 写「移植 `SourceReconciliationTests`、`AppKindComparisonTests`、`BrowserRuleValidationTests`、`CJKVSourceReconciliationTests`」，§10 P0-1 写「移植 ISP 用例」，§4 的 `InputSourceReconciler` 又要求「照 SourceReconciliationCore」。在 GPLv3 下把测试文件或 reducer 逐行搬进 Baton 属于衍生作品，闭源分发会连带。**要求**：把「移植」统一改成「按行为规格重写」，测试用例只用行为陈述（输入 → 期望 action 序列）表达，不复制 ISP 的测试代码、注释与命名结构；§11 补一句出处声明口径。

> [!WARNING] **§5 缺「设置页改完规则/默认源后立即重算当前上下文」这条规格，重构后会被当成「没保存成功」。**
> ISP 有专门通路：`PreferencesVM.notifyRuntimeRulesChanged()`（`:110-112`）→ `runtimeRuleChangeNotifier.changes`（`:10-27`，`@Published version` + `dropFirst`）→ `ApplicationVM.watchRuntimeRuleChange()`（`:97-111`）用**当前 App** 重新构造 `AppKind` 推回 `appKind` 流（并同样过滤自身的临时窗口激活）。正文 §5 的 R1–R14 全是「事件驱动」，没有「配置变更」这一类 action；§10 的 P0-1…P0-5 也没有对应验收。Baton 的规则是 JSON 文件 + 设置页写入，缺这条通路就会出现「改了 github.com 的规则，得切走再切回来才生效」。**要求**：§5 加 `R15 配置变更`（改规则 / 改默认源 / 改缓存策略 → 重算当前 context，必要时重新 select），并在 P0-3 验收里加「改规则后当前 App 立即按新规则切换」。

> [!WARNING] **§5 R11 的去重层级不够；浏览器上下文引导缺规格，快速 Cmd+Tab 会重复起引导、读到半成品 URL。**
> ISP 是两级去重：先把激活流 `removeDuplicates()`（按 `NSRunningApplication`，`ApplicationVM.swift:63`），再 `.removeDuplicates(by: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) })`（`:93`）。中间套 `flatMapLatest`（`:68`）——换 App 时旧 App 的 AX 订阅链被取消。浏览器分支还多两件事：`Timer.interval(seconds: 1).prepend(Date())` 反复 `focusedUIElement(...)` 直到 AX 可读才挂 `.focusedUIElementChanged/.titleChanged/.windowCreated`（`:72-86`），并 `.filter { $0.notification != .windowCreated }` 把 windowCreated 排除在浏览器监听之外（只给 floating 用）。正文 R11 只有「context 或 source 真变才下发」，实现时会 (a) 同一次激活的三个通知（didActivate + Space + AX）各跑一遍浏览器引导；(b) 浏览器刚启动、AX 还读不到时落到「无网站规则」分支并把脏值写进 `memory`。**要求**：R11 拆成「App 级去重」+「context 级去重」两条，另加 R16 写浏览器引导的 1s 重试与「未读到 URL 时不缓存、不套网站规则」。

> [!WARNING] **§6 步骤 1 的 `cancelPendingWorkItems()` 语义漏了三件事，§11 的「快速连续切 10 次」会直接命中。**
> ISP 原版（`:319-325`）做的是：`temporarySelection.cancel()`、`syntheticEventEndTime = 0`、**`closeTemporaryInputWindow(restorePreviousApplication: true)`**，然后才取消 work items。正文只写「取消未执行的回调、清临时窗口状态」——漏了关窗（靠 `scheduleWorkItem(after: 0.08)` 关窗的那次回调正好被取消，key window 会残留并持续抢焦点）、漏了还原上一个 App、也漏了清合成事件抑制窗口。**要求**：把这三步写进 §6 步骤 1 的字面语义；另外注意 `closeTemporaryInputWindow` 里「只有 frontmost 仍是 Baton 才 `activate` 回原 App」这个判定（`:414-420`）是正文没写但必须有的（WorkBuddy 也已点到），实现时直接照抄即可。

> [!TIP] **§2–§6 全部引用方式是 `file:line`，建议改成「文件 + 符号名」，否则 ISP 一更新就集体失效。**
> 正文有 20 多处行号（`InputSourceService.swift:835-855`、`PreferencesVM+AppKeyboardCache.swift:64-102`、`SourceReconciliationCore.swift:152-184`…）。本次抽查的 4 处 Baton 侧与 4 处 ISP 侧行号都对得上，说明作者读得很细；但这类引用在 ISP 提交一次就偏，后面没人能复核。改成 `文件 · 函数名`（必要时附行号），并在文末维护一张「ISP 版本快照（commit/tag）」更省事。同理，`6327 行 Swift` 这个基线数字建议标注口径与日期。

> [!NOTE] **§1 依据里的「6327 行 Swift」对不上任何口径，会让人低估工作量。**
> 实测：`Input Source Pro/` 目标 **18530 行 / 185 文件**，`Tests/` 5260 行，全仓 24857 行；只看输入法子系统（`Utilities/InputSource/*` + `AppKind.swift` + `PreferencesVM+AppKeyboardCache.swift` + `InputSourceVM.swift`）约 **3089 行**。正文要复刻的范围明显更接近后者而不是 6327。建议改写为「输入法子系统约 3.1k 行，全 App 18.5k 行（截至某 commit）」，否则 §10 的 P0 排期没有可靠分母。
