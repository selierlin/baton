import AppKit
import Carbon.HIToolbox
import ImageIO
import os

public extension Notification.Name {
    /// 历史有增删改（采集、清空、OCR 回填标题），面板据此重读。
    static let batonClipboardDidChange = Notification.Name("com.selier.baton.clipboardDidChange")
}

/// 剪贴板服务：监听 → 入库 → 面板 → 回写。
///
/// 回写的两个约束：
/// 1. 写自己的剪贴板会让 `changeCount` +1，必须 `noteSelfPasteboardWrite()`，否则历史会自我繁殖。
/// 2. 粘贴到前台要先把焦点还给之前的 App，再合成 ⌘V。
@MainActor
public final class ClipboardService {
    public let store: ClipboardStore

    private let hub: EventHub
    private let log = Logger(subsystem: "com.selier.baton", category: "clipboard")
    private var panel: ClipboardPanelController?
    private var task: Task<Void, Never>?
    /// 后台采集任务串行链：上一次没落完，下一次排队等，保证顺序
    private var captureTask: Task<Void, Never>?
    private var previousApp: NSRunningApplication?
    private var ocrTasks: [String: Task<Void, Never>] = [:]
    /// 粘贴栈：还剩几条等着依次粘
    private var pasteStack: [ClipItem] = []
    /// 栈上次写完后剪贴板的 changeCount。对不上就说明剪贴板被别处改过。
    private var stackChangeCount = 0
    private var stackMonitor: Any?
    private var stackPasteDown = false

    public init(store: ClipboardStore, hub: EventHub) {
        self.store = store
        self.hub = hub
    }

    public func start() {
        guard task == nil else { return }

        if panel == nil {
            let panel = ClipboardPanelController(store: store)
            panel.onCommit = { [weak self] item, paste, plainText in
                self?.commit(item, paste: paste, plainText: plainText)
            }
            panel.onCommitStack = { [weak self] items in
                self?.startPasteStack(items: items)
            }
            self.panel = panel
        }

        task = Task { [weak self] in
            guard let self else { return }
            for await event in hub.events(buffering: 32) {
                switch event {
                case .clipboardChanged:
                    capturePasteboard()
                case .scroll, .frontAppChanged:
                    break
                }
            }
        }

        collectGarbage()
    }

    public func stop() {
        task?.cancel()
        task = nil
        panel?.hide()
        ocrTasks.values.forEach { $0.cancel() }
        ocrTasks.removeAll()
    }

    public func showHistory() {
        // 面板一出现 Baton 就成了前台，必须提前记住该把焦点还给谁
        stopPasteStack()
        previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        if panel == nil { start() }
        panel?.show()
        log.debug("剪贴板面板打开")
    }

    public func hideHistory() {
        panel?.hide()
    }

    // MARK: - 采集

    /// 采集。剪贴板数据由源进程懒提供，刚变更时偶尔读到「有类型但长度为 0」，
    /// 读不到就短暂重试；这种空读不改变 changeCount，不重试这条就永久丢了。
    ///
    /// **读板、算哈希、PNG 重编码、写 blob、入库全在后台**：复制一张大图这条链
    /// 实测能占住主线程上百毫秒，表现就是「按 ⌘C 之后界面顿一下」。
    /// 主线程只留「取一下源 App、判一下是不是机密」两件几乎不花时间的事。
    private func capturePasteboard() {
        let sourceApp = currentSourceApp()
        let types = (NSPasteboard.general.types ?? []).map(\.rawValue)
        guard !PasteboardReader.isSecret(types: types) else { return }

        let store = self.store
        let logger = self.log
        let previous = captureTask
        // 回主线程收尾。单独提出来是为了只把「要通知的东西」带过去，
        // 不在 detached 任务里抓 self（会把整个服务跨隔离域发过去）
        let finish: @MainActor (ClipItem, Bool, Int, ClipKind) -> Void = { [weak self] item, deduplicated, removed, kind in
            guard let self else { return }
            if removed > 0 { self.collectGarbage() }
            if !deduplicated, kind == .image {
                self.scheduleImageTitle(item: item)
            }
            NotificationCenter.default.post(name: .batonClipboardDidChange, object: nil)
        }
        captureTask = Task.detached(priority: .utility) {
            // 串行：上一次没落完就先等它。连按两次复制时并发读会把同一条读两遍，
            // 入库顺序也会反过来。
            await previous?.value
            let started = Date()

            var snapshot: PasteboardSnapshot?
            for attempt in 0..<3 {
                snapshot = PasteboardReader.read(NSPasteboard.general, sourceApp: sourceApp.name)
                if snapshot != nil { break }
                if attempt < 2 {
                    try? await Task.sleep(for: .milliseconds(80))
                }
            }
            guard let snapshot else {
                ActionLog.fail("clipboard.capture", "empty types=\(types.count)")
                return
            }

            let draft = ClipDraft(
                kind: snapshot.kind,
                contentHash: snapshot.contentHash,
                text: snapshot.text,
                pngData: snapshot.imageData,
                imageExt: snapshot.imageExt,
                pixelWidth: snapshot.pixelWidth,
                pixelHeight: snapshot.pixelHeight,
                byteSize: snapshot.byteSize,
                sourceApp: sourceApp.name,
                sourceBundleID: sourceApp.bundleID,
                meta: snapshot.filePaths,
                contents: snapshot.contents
            )

            do {
                let result = try store.insert(draft)
                var removed = 0
                if !result.deduplicated {
                    removed = try store.trim()
                }
                let kind = snapshot.kind
                ActionLog.action("clipboard.capture",
                                 "kind=\(kind.rawValue) ms=\(Int(Date().timeIntervalSince(started) * 1000)) dedup=\(result.deduplicated)")
                await finish(result.item, result.deduplicated, removed, kind)
            } catch {
                ActionLog.fail("clipboard.capture", "\(error)")
                logger.error("剪贴板入库失败：\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// 采集时的前台 App。事件总线缓存的 frontApp 只在 App 激活时更新，
    /// 复制动作本身不激活 App，所以这里现查更准；面板开着时前台是 Baton 自己，回退到缓存。
    /// bundle id 用来在面板上取 App 图标，名字用于显示与老数据兜底。
    private func currentSourceApp() -> (name: String?, bundleID: String?) {
        let front = NSWorkspace.shared.frontmostApplication
        if let name = front?.localizedName,
           front?.processIdentifier != NSRunningApplication.current.processIdentifier {
            return (name, front?.bundleIdentifier)
        }
        return (hub.frontApp?.name, hub.frontApp?.bundleID)
    }

    // MARK: - 图片标题

    /// 图片只靠「图片 1920×1080」在列表里等于全都长一样，用 OCR 前两行当标题。
    /// 失败就保留尺寸摘要，不影响使用。
    private func scheduleImageTitle(item: ClipItem) {
        guard let path = item.blobPath,
              ClipboardPrefs.shared.ocrTitles,
              ocrTasks[item.id] == nil else { return }
        let url = store.blobURL(forRelativePath: path)

        ocrTasks[item.id] = Task { [weak self] in
            defer { self?.ocrTasks[item.id] = nil }
            guard let text = await Self.recognizeTitle(at: url), !Task.isCancelled else { return }
            guard let self else { return }
            do {
                try self.store.updateText(id: item.id, text: text)
                NotificationCenter.default.post(name: .batonClipboardDidChange, object: nil)
                self.log.debug("图片标题回填：\(text.prefix(30), privacy: .public)")
            } catch {
                self.log.error("图片标题回填失败：\(String(describing: error), privacy: .public)")
            }
        }
    }

    private static func recognizeTitle(at url: URL) async -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let transport: any OCRTransport = SubprocessOCRTransport()
        guard let result = try? await transport.recognize(OCRRequest(image: image)),
              !result.isEmpty else { return nil }

        let lines = result.lines
            .map { $0.text.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(2)
        let title = lines.joined(separator: " ")
        return title.isEmpty ? nil : String(title.prefix(120))
    }

    // MARK: - 回写

    private func commit(_ item: ClipItem, paste: Bool, plainText: Bool) {
        write(item, plainText: plainText)
        try? store.touch(id: item.id)

        guard paste else {
            restoreFocus()
            return
        }

        restoreFocus()
        // 等焦点真正回到目标 App 再按键，否则 ⌘V 会打到 Baton 自己
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            Self.synthesizePaste()
        }
    }

    // MARK: - 粘贴栈

    /// 多选后回车：第一条直接粘到前台，之后每按一次 ⌘V 自动换下一条。
    ///
    /// 不能在 keyDown 时换：系统还没来得及把当前剪贴板粘出去。
    /// 所以监听 keyUp，此时这一条已经落地，再把下一条写进剪贴板等下次 ⌘V。
    public func startPasteStack(items: [ClipItem]) {
        guard items.count > 1, let first = items.first else { return }
        stopPasteStack()

        pasteStack = Array(items.dropFirst())
        write(first, plainText: false)
        stackChangeCount = NSPasteboard.general.changeCount
        try? store.touch(id: first.id)

        let pasteKey = KeyboardLayout.keyCode(for: "v")
        stackMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.keyCode == pasteKey else { return }
                switch event.type {
                case .keyDown:
                    if event.modifierFlags.contains(.command) { self.stackPasteDown = true }
                case .keyUp:
                    guard self.stackPasteDown else { return }
                    self.stackPasteDown = false
                    // 目标 App 可能是异步处理 ⌘V 的，等它读完剪贴板再换下一条，
                    // 否则按得太快会粘到已经替换掉的内容。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                        self?.advancePasteStack()
                    }
                default:
                    break
                }
            }
        }

        ActionLog.app("clip.stack", "start items=\(items.count)")
        // 只复制第一条，不替用户按 ⌘V：合成的按键会被自己的全局监听收到，
        // 一按下就跳到第二条，反而乱套。
        restoreFocus()
    }

    private func advancePasteStack() {
        // 60ms 的延迟里连粘可能已经结束（最后一条粘完 / 被手工停掉），别再往下换
        guard stackMonitor != nil else { return }
        // 唯一的判断：剪贴板还是不是栈上次写的那份。不是就说明期间有人动过
        // （⌘C、菜单复制、别的 App 写板）——连粘到此为止，别把新内容冲掉。
        guard NSPasteboard.general.changeCount == stackChangeCount else {
            stopPasteStack()
            return
        }
        guard let next = pasteStack.first else {
            finishPasteStack()
            return
        }
        pasteStack.removeFirst()
        write(next, plainText: false)
        stackChangeCount = NSPasteboard.general.changeCount
        try? store.touch(id: next.id)
        ActionLog.app("clip.stack", "next remaining=\(pasteStack.count)")
    }

    /// 最后一条已经粘出去：拆掉监听，并把剪贴板清空。
    ///
    /// 不清空的话，剪贴板里还是最后一条，下一次 `⌘V` 会把它再粘一遍 —— 看着像
    /// 连粘还没结束。清空后 `⌘V` 没有内容可粘，就是用户感知的「粘完了」。
    private func finishPasteStack() {
        guard stackMonitor != nil else { return }
        stopPasteStack()
        NSPasteboard.general.clearContents()
        // 自己改的剪贴板要记账，否则轮询会当成外部复制去读一条空板
        hub.noteSelfPasteboardWrite()
        ActionLog.app("clip.stack", "finish")
    }

    public func stopPasteStack() {
        guard stackMonitor != nil || !pasteStack.isEmpty else { return }
        if let stackMonitor { NSEvent.removeMonitor(stackMonitor) }
        stackMonitor = nil
        pasteStack.removeAll()
        stackPasteDown = false
        ActionLog.app("clip.stack", "stop")
    }

    private func write(_ item: ClipItem, plainText: Bool) {
        let pasteboard = NSPasteboard.general
        var contents = (try? store.contents(for: item.id)) ?? []
        if plainText { contents = ClipType.plainTextOnly(contents) }

        pasteboard.clearContents()

        if contents.isEmpty {
            // 升级前的老记录（理论上迁移已补齐，兜底一次）
            switch item.clipKind {
            case .text, .color:
                pasteboard.setString(item.text ?? "", forType: .string)
            case .image:
                if let path = item.blobPath,
                   let data = try? Data(contentsOf: store.blobURL(forRelativePath: path)) {
                    pasteboard.setData(data, forType: .png)
                }
            case .file:
                let urls = (item.meta ?? "").split(separator: "\n")
                    .map { URL(fileURLWithPath: String($0)) as NSURL }
                if !urls.isEmpty { pasteboard.writeObjects(urls) }
            }
        } else {
            var fileItems: [NSPasteboardItem] = []
            for content in contents {
                let data = content.value ?? content.blobPath.flatMap {
                    try? Data(contentsOf: store.blobURL(forRelativePath: $0))
                }
                guard let data else { continue }

                if content.type == ClipType.fileURL {
                    // 多文件必须靠 writeObjects 才能一起粘出去
                    let pasteItem = NSPasteboardItem()
                    pasteItem.setData(data, forType: .fileURL)
                    fileItems.append(pasteItem)
                } else {
                    pasteboard.setData(data, forType: NSPasteboard.PasteboardType(content.type))
                }
            }
            if !fileItems.isEmpty {
                pasteboard.writeObjects(fileItems)
            }
        }

        hub.noteSelfPasteboardWrite()
    }

    private func restoreFocus() {
        guard let app = previousApp,
              app.processIdentifier != NSRunningApplication.current.processIdentifier else {
            previousApp = nil
            return
        }
        previousApp = nil
        // macOS 14 起，后台 App 直接激活别的 App 经常被系统忽略，焦点会留在
        // Baton 自己这个已经没有窗口的进程上，合成出来的 ⌘V 就没人接。
        // 先把自己藏起来，让系统把前台交还，再显式激活兜底。
        NSApp.hide(nil)
        if !app.activate(options: [.activateIgnoringOtherApps]) {
            ActionLog.app("clip.restoreFocus", "activate-failed app=\(app.localizedName ?? "?")")
        }
    }

    private static func synthesizePaste() {
        guard CGPreflightPostEventAccess() else {
            ActionLog.app("clip.paste", "no-post-event-access")
            NSSound.beep()
            return
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        // 粘贴期间屏蔽本地键盘事件，避免回灌自己
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )

        let keyCode = KeyboardLayout.keyCode(for: "v")
        var flags: CGEventFlags = .maskCommand
        // 左右修饰键标记，Chromium 系靠它区分
        flags.insert(CGEventFlags(rawValue: 0x000008))

        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cgSessionEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cgSessionEventTap)
    }

    // MARK: - 维护

    private func collectGarbage() {
        do {
            let removed = try store.collectOrphanBlobs()
            if removed > 0 { log.info("回收 \(removed) 个孤儿 blob") }
        } catch {
            log.error("blob 回收失败：\(String(describing: error), privacy: .public)")
        }
    }
}

/// 按当前键盘布局找字符对应的键码。
///
/// 写死 0x09 只对 QWERTY 成立：Dvorak、「Dvorak - QWERTY ⌘」这类布局里 v 不在那个位置，
/// 合成的 ⌘V 会粘出别的东西。
enum KeyboardLayout {
    static func keyCode(for character: Character, fallback: CGKeyCode = 0x09) -> CGKeyCode {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return fallback
        }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        let target = String(character).lowercased()

        return data.withUnsafeBytes { buffer -> CGKeyCode in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return fallback
            }
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(
                    layout,
                    UInt16(code),
                    UInt16(kUCKeyActionDisplay),
                    0,
                    UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeys,
                    chars.count,
                    &length,
                    &chars
                )
                guard status == noErr, length > 0 else { continue }
                if String(utf16CodeUnits: chars, count: length).lowercased() == target {
                    return CGKeyCode(code)
                }
            }
            return fallback
        }
    }
}
