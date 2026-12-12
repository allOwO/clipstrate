import AppKit

/// 应用生命周期与顶层持有者。持有唯一的 `StatusItemController`（菜单栏图标）。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?

    // 采集链路（M1 面板/Popover 会复用 historyStore）。
    private var historyStore: HistoryStore?
    private var blobStore: BlobStore?
    private var clipboardMonitor: ClipboardMonitor?
    private var retentionJanitor: RetentionJanitor?
    private var backupService: BackupService?
    private var automaticBackupCoordinator: AutomaticBackupCoordinator?
    private var backupQueueStatus = AutomaticBackupQueueStatus.idle
    private var janitorTask: Task<Void, Never>?
    private var attentionWatchTask: Task<Void, Never>?
    private var onboardingController: OnboardingController?
    private let hotkeyCenter = HotkeyCenter()
    private let loginItemManager: any LoginItemManaging = SystemLoginItemManager()
    private let cloudBackupTransport = CloudDocsTransport()
    private var panelController: PanelController?
    private var popoverController: PopoverController?
    private var pasteService: PasteService?
    private var entityHUDController: EntityHUDController?
    // 〔P1〕忽略名单与堆栈（01 §7.3 / §10）。
    let ignoreListStore = IgnoreListStore.makeDefault()
    private let clipboardStack = ClipboardStack()
    private var clearedThrough: Int64 = 0
    private var settingsWindowController: SettingsWindowController?
    /// 滚动事件营救（macOS 26 滚动事件坐标损坏导致拖动冻结的工作区，见类型注释）。
    private let scrollRescue = ScrollEventRescue()
    /// 快速轻扫惯性救援（macOS 26 SwiftUI 丢弃短手势惯性列的工作区，见类型注释）。
    private let scrollAssist = MomentumScrollAssist()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 与 LSUIElement 双保险：无 Dock 图标、不抢激活态。
        NSApp.setActivationPolicy(.accessory)

        // 设置项默认值必须在任何读取之前注册（02 §5 基线）。
        Settings.registerDefaults()
        // 单测用独立数据库与粘贴板，测试宿主不启动真实历史的轮询、清理和备份。
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        synchronizeLaunchAtLogin()

        statusItemController = StatusItemController()
        scrollRescue.install()
        scrollAssist.install()
        startCapture()

        // 预热唤出面板（常驻隐藏），⌥V 切换显示（不抢焦点）。
        let panel = PanelController(historyStore: historyStore, blobStore: blobStore, chopOverlayBuilder: nil)
        let paste = PasteService(historyStore: historyStore, blobStore: blobStore)
        pasteService = paste
        panelController = panel
        hotkeyCenter.setSummonHandler { [weak panel] in panel?.toggle() }
        panel.setPasteHandler { [weak panel, weak paste] item, plainText, source in
            Task { @MainActor [weak panel, weak paste] in
                guard let paste else { return }
                // 数字键走「按下后」设置，⏎/点击走「单击/回车」设置（01 §3.5）。
                let action = source == .press ? Settings.pressAction : Settings.returnAction
                // 面板是 key window：要自动粘贴，须先收起面板把 key 焦点交回原 App，
                // 否则合成的 ⌘V 会落在面板上（只复制不粘）。
                let willPaste = action == .paste && AXPermission.isTrusted
                if willPaste {
                    panel?.hideImmediately()
                    try? await Task.sleep(for: .milliseconds(60))   // 等原 App 重新激活、焦点归位
                } else {
                    panel?.hide()
                }
                let result = await paste.perform(
                    item: item,
                    plainText: plainText || Settings.plainTextDefault,
                    action: action
                )
                switch result {
                // 复制成功不提示：面板已收起、剪贴板已就绪，胶囊只是重复告知（也遮挡视线）。
                // 仅在「需要用户补一步 ⌘V」或彻底失败时才提示。
                case .copiedNeedsManualPaste: ToastPresenter.shared.show("已复制，请 ⌘V 粘贴")
                case .unavailable: ToastPresenter.shared.show("无法粘贴该条目")
                case .copied, .pasted: break
                }
            }
        }

        // 分词层（B 线 ChopOverlay）挂载到面板 overlay 槽位；副作用注入到 UI/System 边界。
        let chopActions = ChopOverlayActions(
            copyText: { [weak paste] text in paste?.copyPlainText(text) },
            pasteText: { [weak paste] text in paste?.pastePlainText(text) },
            showToast: { text in ToastPresenter.shared.show(text) }
        )
        panel.setChopOverlayBuilder(ChopOverlayFactory.makeBuilder(actions: chopActions))

        // EntityHUD（入口 B，01 §4.1）：复制含实体文本 → 右上角胶囊；⌥X 全局展开分词层。
        let hud = EntityHUDController { [weak panel] payload in
            panel?.presentChopOverlay(for: payload.item)
        }
        entityHUDController = hud
        hotkeyCenter.setChopHandler { [weak hud] in hud?.expandIfVisible() }

        // 〔P1〕堆栈：⌃⇧C 开关、⌃⇧V 弹栈顶并粘贴（01 §10）。
        hotkeyCenter.setStackToggleHandler { [weak self] in self?.toggleStack() }
        hotkeyCenter.setStackPasteHandler { [weak self] in self?.popStackAndPaste() }

        // 菜单栏 Popover：左键图标弹出，右键弹菜单（设置…/关于/退出）。
        let popover = PopoverController(historyStore: historyStore, blobStore: blobStore)
        popoverController = popover
        popover.model.onCleared = { [weak self] lastID in
            guard let self else { return }
            clearedThrough = max(clearedThrough, lastID)
            panelController?.historyCleared()
            entityHUDController?.dismiss()
            CardAssetLoader.shared.removeCachedPreviews()
            Task { [clipboardStack] in await clipboardStack.discardHistory(through: lastID) }
            scheduleAutomaticBackup(.history)
        }
        statusItemController?.onLeftClick = { [weak self, weak popover] button in
            // 顺带重算黄点：覆盖启动后授权被撤销、watch 循环已退出的情况。
            self?.refreshAttention()
            popover?.toggle(relativeTo: button)
        }
        statusItemController?.onSettings = { [weak self] in self?.openSettings() }
        statusItemController?.onAbout = { [weak self] in self?.openAbout() }
        popover.onSettings = { [weak self] in self?.openSettings() }
        popover.onAbout = { [weak self] in self?.openAbout() }
        popover.setCopyHandler { [weak paste] item in
            Task { @MainActor [weak paste] in
                guard let paste else { return }
                // 点击条目 = 复制到剪贴板顶部（仅复制，不合成 ⌘V）。
                let result = await paste.perform(item: item, plainText: Settings.plainTextDefault, action: .copy)
                switch result {
                // 同上：复制成功静默，只报失败。
                case .copied, .pasted, .copiedNeedsManualPaste: break
                case .unavailable: ToastPresenter.shared.show("无法复制该条目")
                }
            }
        }

        if !Settings.onboardingDone {
            showOnboarding()
        }
        refreshAttention()

        Log.app.info("Clipstrate launched (v\(Bundle.main.shortVersion, privacy: .public))")
    }

    /// 打开历史库与 blob 存储并启动剪贴板轮询。任一步失败仅记录降级，不崩溃。
    private func startCapture() {
        do {
            let store = try HistoryStore.makeDefault()
            let blobs = try BlobStore.makeDefault()
            let monitor = ClipboardMonitor(
                store: store,
                blobs: blobs,
                onCapture: { [weak self] item in
                    Task { @MainActor in self?.handleCaptured(item) }
                },
                isIgnored: { [ignoreListStore] bundleID in
                    (try? await ignoreListStore.contains(bundleIdentifier: bundleID)) ?? false
                }
            )
            let janitor = RetentionJanitor(store: store, blobs: blobs)
            historyStore = store
            blobStore = blobs
            clipboardMonitor = monitor
            retentionJanitor = janitor
            let backup = BackupService(
                historyStore: store,
                blobStore: blobs,
                ignoreListStore: ignoreListStore
            )
            backupService = backup
            let coordinator = AutomaticBackupCoordinator(
                backupService: backup,
                transport: cloudBackupTransport
            )
            automaticBackupCoordinator = coordinator
            Task {
                await coordinator.setQueueStatusHandler { [weak self] status in
                    Task { @MainActor [weak self] in self?.backupQueueStatus = status }
                }
            }
            if Settings.backupAutoICloud {
                Task {
                    await coordinator.schedule(Set([.settings, .ignoreList, .history]))
                }
            }
            Task { await monitor.start() }
            startJanitor(janitor)
        } catch {
            Log.app.error("capture 初始化失败：\(String(describing: error), privacy: .public)")
        }
    }

    /// 启动即清一次，之后每小时一次（01 §2）。
    private func startJanitor(_ janitor: RetentionJanitor) {
        janitorTask = Task {
            while !Task.isCancelled {
                do {
                    try await janitor.runOnce()
                    // 清理删掉条目同样让面板快照过期（捕获之外的另一条过期路径）。
                    await MainActor.run { [weak self] in self?.panelController?.refreshSnapshotIfHidden() }
                } catch { Log.store.error("retention 清理失败：\(String(describing: error), privacy: .public)") }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        janitorTask?.cancel()
        janitorTask = nil
        attentionWatchTask?.cancel()
        attentionWatchTask = nil
        let coordinator = automaticBackupCoordinator
        Task { await coordinator?.cancel() }
        panelController?.tearDown()
        popoverController?.tearDown()
        entityHUDController?.dismiss()
        ToastPresenter.shared.tearDown()
        scrollRescue.uninstall()
        scrollAssist.uninstall()
    }

    /// 堆栈开启时入栈（enqueue 内部判 enabled）；文本条目再做实体检测弹 EntityHUD（01 §4.1 B / §10）。
    private func handleCaptured(_ item: ClipItem) {
        if let id = item.id, id <= clearedThrough { return }
        Task { [clipboardStack] in await clipboardStack.enqueue(item) }
        // 面板隐藏时顺手刷新它的快照：否则这条新条目要等下次唤出、在面板已经显示出来
        // 之后才补进去，表现为窗口改尺寸 + 新卡重放进场动画（长时间不用后尤其明显）。
        panelController?.refreshSnapshotIfHidden()
        if Settings.backupAutoICloud, let coordinator = automaticBackupCoordinator {
            Task { await coordinator.schedule(.history) }
        }
        guard item.kind == .text, let text = item.plainText, !text.isEmpty else { return }
        Task { @MainActor [weak self] in
            let entities = await Task.detached(priority: .utility) {
                EntityDetector().entities(in: text)
            }.value
            guard !entities.isEmpty, let self else { return }
            if let id = item.id, id <= self.clearedThrough { return }
            self.entityHUDController?.show(item: item, entities: entities)
        }
    }

    /// 打开通铺式设置窗口（单例复用）。
    private func openSettings() {
        refreshAttention()
        refreshLatestCloudBackupDate()
        if settingsWindowController == nil {
            let actions = SettingsActions(
                settingChanged: { [weak self] key in self?.handleSettingChanged(key) },
                ignoreListChanged: { [weak self] in
                    self?.scheduleAutomaticBackup(.ignoreList)
                },
                backupState: { [weak self] in
                    self?.currentBackupState() ?? .unavailable
                },
                backupNow: { [weak self] in self?.backupToICloud() },
                restoreFromCloud: { [weak self] in self?.chooseCloudBackupToRestore() },
                importBackup: { [weak self] in self?.chooseBackupToImport() },
                exportBackup: { [weak self] in self?.chooseBackupDestination() }
            )
            settingsWindowController = SettingsWindowController(
                actions: actions,
                loginItemManager: loginItemManager,
                ignoreListStore: ignoreListStore
            )
        }
        settingsWindowController?.show()
    }

    /// 只在打开设置时扫描一次目录，让另一台 Mac 创建的最新备份也能显示；
    /// 不常驻监听 iCloud 目录。
    private func refreshLatestCloudBackupDate() {
        guard let latest = try? cloudBackupTransport.backups().first else { return }
        let timestamp = latest.modifiedAt.timeIntervalSince1970
        if timestamp > Settings.backupLastUploadAt {
            Settings.setBackupLastUploadAt(timestamp)
        }
    }

    private func handleSettingChanged(_ key: String) {
        Log.app.debug("setting changed: \(key, privacy: .public)")
        guard let coordinator = automaticBackupCoordinator else { return }
        if key == SettingsKey.backupAutoICloud {
            if Settings.backupAutoICloud {
                Task {
                    await coordinator.schedule(Set([.settings, .ignoreList, .history]))
                }
            } else {
                Task { await coordinator.cancel() }
            }
            return
        }
        guard Settings.backupAutoICloud else { return }
        let change: BackupChange = key == SettingsKey.backupIncludeHistory
            ? .history
            : .settings
        Task { await coordinator.schedule(change) }
    }

    private func scheduleAutomaticBackup(_ change: BackupChange) {
        guard Settings.backupAutoICloud,
              let coordinator = automaticBackupCoordinator else { return }
        Task { await coordinator.schedule(change) }
    }

    private func currentBackupState() -> SettingsBackupState {
        guard cloudBackupTransport.isAvailable else { return .unavailable }
        if Settings.backupAutoICloud, let fireAt = backupQueueStatus.nextFireAt {
            let time = fireAt.formatted(date: .omitted, time: .shortened)
            return .available(status: "有新变更，将于 \(time) 自动备份")
        }
        if Settings.backupLastUploadAt > 0 { return .available(status: "已备份") }
        if Settings.backupAutoICloud { return .available(status: "待上传") }
        return .available(status: "可用")
    }

    private func backupToICloud() {
        guard let coordinator = automaticBackupCoordinator else {
            ToastPresenter.shared.show("历史库不可用，无法备份")
            return
        }
        let selection = BackupSelection.currentSettings
        Task { @MainActor in
            do {
                _ = try await coordinator.backupNow(selection: selection)
                ToastPresenter.shared.show("已备份到 iCloud Drive ✓")
            } catch {
                ToastPresenter.shared.show(error.localizedDescription)
                Log.store.error(
                    "手动 iCloud 备份失败：\(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private func chooseCloudBackupToRestore() {
        let available: [BackupFile]
        do {
            available = try cloudBackupTransport.backups()
        } catch {
            ToastPresenter.shared.show(error.localizedDescription)
            return
        }
        guard !available.isEmpty else {
            ToastPresenter.shared.show("iCloud Drive 中还没有备份")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "从 iCloud 恢复"
        panel.prompt = "选择"
        panel.directoryURL = cloudBackupTransport.directoryURL
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK,
              let selectedURL = panel.url,
              let file = available.first(where: { $0.url == selectedURL })
                ?? available.first(where: { $0.displayName == selectedURL.lastPathComponent })
        else { return }

        confirmAndRestoreCloudBackup(file)
    }

    private func confirmAndRestoreCloudBackup(_ file: BackupFile) {
        let confirmation = NSAlert()
        confirmation.messageText = "从 \(file.displayName) 恢复？"
        confirmation.informativeText = "恢复前会先在本机保存一份当前数据快照。设置和忽略名单将覆盖，历史会去重合并。"
        confirmation.alertStyle = .warning
        confirmation.addButton(withTitle: "恢复")
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        restoreCloudBackup(file)
    }

    private func restoreCloudBackup(_ file: BackupFile) {
        guard let backupService else {
            ToastPresenter.shared.show("历史库不可用，无法恢复")
            return
        }
        let transport = cloudBackupTransport
        Task { @MainActor [weak self] in
            do {
                let source = try await transport.materialize(file) { percent in
                    Task { @MainActor in
                        let text = percent.map { "正在从 iCloud 下载 \(Int($0))%" }
                            ?? "正在从 iCloud 下载…"
                        ToastPresenter.shared.show(text, duration: 5)
                    }
                }
                let snapshots = try AppPaths.restoreSnapshotsDirectory()
                let snapshot = snapshots.appendingPathComponent(
                    BackupNaming.restoreSnapshotFilename()
                )
                try await backupService.exportArchive(
                    to: snapshot,
                    selection: BackupSelection(
                        settings: true,
                        ignoreList: true,
                        history: true
                    )
                )
                let result = try await backupService.importArchive(from: source)
                try self?.applyImportedLoginItem(result.requestedLaunchAtLogin)
                ToastPresenter.shared.show(
                    "恢复完成：新增 \(result.history.insertedCount) 条，跳过 \(result.history.duplicateCount) 条重复"
                )
            } catch {
                ToastPresenter.shared.show(error.localizedDescription)
                Log.store.error(
                    "iCloud 恢复失败：\(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private func chooseBackupDestination() {
        guard let backupService else {
            ToastPresenter.shared.show("历史库不可用，无法导出")
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出 Clipstrate 备份"
        panel.nameFieldStringValue = Self.backupFilename()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let selection = BackupSelection.currentSettings
        Task { @MainActor in
            do {
                try await backupService.exportArchive(
                    to: destination,
                    selection: selection
                )
                ToastPresenter.shared.show("备份已导出 ✓")
            } catch {
                ToastPresenter.shared.show(error.localizedDescription)
                Log.store.error("导出备份失败：\(String(describing: error), privacy: .public)")
            }
        }
    }

    private func chooseBackupToImport() {
        guard let backupService else {
            ToastPresenter.shared.show("历史库不可用，无法导入")
            return
        }
        let panel = NSOpenPanel()
        panel.title = "导入 Clipstrate 备份"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let source = panel.url else { return }
        guard source.pathExtension.lowercased() == "clipstrate" else {
            ToastPresenter.shared.show("请选择 .clipstrate 备份文件")
            return
        }

        let confirmation = NSAlert()
        confirmation.messageText = "导入此备份？"
        confirmation.informativeText = "设置和忽略名单将覆盖当前值；剪贴板历史会按内容去重合并。"
        confirmation.alertStyle = .warning
        confirmation.addButton(withTitle: "导入")
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }

        Task { @MainActor [weak self] in
            do {
                let result = try await backupService.importArchive(from: source)
                try self?.applyImportedLoginItem(result.requestedLaunchAtLogin)
                let inserted = result.history.insertedCount
                let duplicates = result.history.duplicateCount
                ToastPresenter.shared.show("导入完成：新增 \(inserted) 条，跳过 \(duplicates) 条重复")
            } catch {
                ToastPresenter.shared.show(error.localizedDescription)
                Log.store.error("导入备份失败：\(String(describing: error), privacy: .public)")
            }
        }
    }

    private func applyImportedLoginItem(_ enabled: Bool?) throws {
        guard let enabled else { return }
        try loginItemManager.setEnabled(enabled)
        Settings.setLaunchAtLogin(loginItemManager.state.isSelected)
    }

    private static func backupFilename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        return "Clipstrate-backup-\(formatter.string(from: now)).clipstrate"
    }

    private func openAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel()
    }

    /// 首次启动应用规格默认值；之后始终以系统登录项状态为准，
    /// 避免 UserDefaults 显示“开”而 SMAppService 实际未注册。
    private func synchronizeLaunchAtLogin() {
        if !Settings.hasPersistedLaunchAtLoginPreference {
            do {
                try loginItemManager.setEnabled(true)
            } catch {
                Log.app.error("默认注册登录项失败：\(String(describing: error), privacy: .public)")
            }
        }
        Settings.setLaunchAtLogin(loginItemManager.state.isSelected)
    }

    private func toggleStack() {
        Task { [clipboardStack] in
            let state = await clipboardStack.toggle()
            ToastPresenter.shared.show(state.isEnabled ? "堆栈已开启" : "堆栈已关闭")
        }
    }

    private func popStackAndPaste() {
        Task { @MainActor [weak self, clipboardStack] in
            guard let item = await clipboardStack.dequeue() else {
                ToastPresenter.shared.show("堆栈为空")
                return
            }
            guard let paste = self?.pasteService else { return }
            _ = await paste.perform(item: item, plainText: Settings.plainTextDefault, action: .paste)
        }
    }

    private func showOnboarding() {
        let controller = OnboardingController { [weak self] in
            Settings.setOnboardingDone(true)
            self?.refreshAttention()
            self?.onboardingController = nil
        }
        onboardingController = controller
        controller.show()
    }

    /// 权限齐全则去掉黄点，缺失则标黄点（01 §8）。系统对这两项授权都没有变更通知，
    /// 缺失期间轻量轮询兜底，用户在系统设置里授权后黄点数秒内自动消失，无需重启。
    private func refreshAttention() {
        let ok = PrivacyGate.isPasteboardAllowed && AXPermission.isTrusted
        statusItemController?.setNeedsAttention(!ok)
        if ok {
            attentionWatchTask?.cancel()
            attentionWatchTask = nil
        } else if attentionWatchTask == nil {
            attentionWatchTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let self else { return }
                    if PrivacyGate.isPasteboardAllowed && AXPermission.isTrusted {
                        self.statusItemController?.setNeedsAttention(false)
                        self.attentionWatchTask = nil
                        return
                    }
                }
            }
        }
    }
}
