// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplaySleepController.swift
// 外接屏息屏 / 软件断开控制器（DISPLAY-1 / DISPLAY-2）
//
// 目标：只让外接显示器息屏或断开，内建屏继续工作（2026-11-12 / 2026-12-09 需求）。
//
// 双路径：
//   ① 首选软件断开（DISPLAY-2，ExternalDisplayConnector）：通过私有 SPI
//      CGSConfigureDisplayEnabled(false) 把外接屏从桌面拓扑断开——窗口自动迁回
//      内建屏、鼠标不越界、系统停止输出视频信号使显示器自行待机，等价「拔掉 HDMI」；
//   ② 兼容模式（仅遮黑）或私有连接器不可用/失败时：回退到全黑覆盖窗 + DDC/CI
//      硬件软关（VCP 0xD6=0x04），保留双屏布局不变。
//
// 安全：
//   - 没有「活动且为主显示器的内建屏」时拒绝操作，避免无屏幕可用；
//   - 持久化已主动断开的硬件指纹：即使进程异常退出，下次启动也能自动重连自愈；
//   - 退出工具箱、SIGTERM、系统睡眠前同步恢复连接/点亮并撤掉遮黑窗；
//   - 显示器热插拔事件驱动对账，区分「软件断开中」「用户/系统手动恢复」「物理拔线」。
//
// 能耗：空闲零 Timer、零轮询。

import AppKit
import Combine

/// 外接屏息屏 / 软件断开控制器（单例；菜单栏、Popover 共用同一状态）
final class ExternalDisplaySleepController: ObservableObject {

  static let shared = ExternalDisplaySleepController()

  // MARK: - 对外状态

  enum SleepingMode: Equatable {
    /// 软件断开连接（桌面拓扑已移除，窗口回到内建屏，显示器无信号待机）
    case disconnected
    /// DDC 回读确认面板已断电（兼容模式）
    case hardware
    /// 全黑窗口遮住（背光仍亮）
    case software
  }

  struct DisplayInfo: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int

    var resolutionText: String { "\(pixelWidth)×\(pixelHeight)" }
  }

  @Published private(set) var displays: [DisplayInfo] = []
  @Published private(set) var sleepingMode: SleepingMode?
  @Published private(set) var hardwareAvailable = false
  @Published private(set) var disconnectAvailable = false
  @Published private(set) var isWorking = false
  @Published private(set) var lastMessage: String?

  /// 兼容模式（仅遮黑）：只遮黑 / DDC，不走软件断开（默认 false）
  @Published var softwareOnly: Bool {
    didSet {
      UserDefaults.standard.set(softwareOnly, forKey: AppSettings.externalDisplaySoftwareOnly)
      if softwareOnly, sleepingMode == .disconnected {
        lastMessage = "「仅遮黑」只影响下一次操作；当前外接屏仍是软件断开状态"
      } else if softwareOnly, sleepingMode == .hardware {
        lastMessage = "兼容模式只影响下一次息屏；当前仍是硬件息屏"
      }
    }
  }

  // MARK: - 私有状态

  private var overlays: [CGDirectDisplayID: ExternalDisplayBlackoutWindow] = [:]
  private var disconnectedRecords: [ExternalDisplayIdentity] = []
  private var preservedBuiltInDisplayID: CGDirectDisplayID?
  private var preservedBuiltInMode: ExternalDisplayModeSnapshot?
  private var builtInDisplayIsMain = false
  private var hardwareCommandSent = false
  private var started = false
  /// 操作世代号：防止「睡眠前 restore」后迟到的 DDC/结算回调把状态写错
  private var operationGeneration = 0

  private init() {
    softwareOnly = UserDefaults.standard.object(
      forKey: AppSettings.externalDisplaySoftwareOnly
    ) as? Bool ?? false
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - 生命周期

  /// App 启动时调用一次；含上次异常退出遗留断开屏的自愈恢复，无常驻开销。
  func start() {
    guard !started else { return }
    started = true
    disconnectAvailable = ExternalDisplayConnector.shared.isAvailable
    recoverPersistedDisconnectedDisplaysIfNeeded()
    refreshDisplays()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleScreenChange),
      name: NSApplication.didChangeScreenParametersNotification,
      object: nil
    )
    probeHardwareAsync()
    Logger.info(
      "ExternalDisplaySleepController: 已启动（外接屏 \(displays.count) 块，软断开=\(disconnectAvailable)）",
      module: "ExternalDisplay"
    )
  }

  private func probeHardwareAsync() {
    guard !displays.isEmpty, sleepingMode != .disconnected else {
      if displays.isEmpty { hardwareAvailable = false }
      return
    }
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let available = ExternalDisplayDDC.shared.probe()
      DispatchQueue.main.async {
        guard let self else { return }
        self.hardwareAvailable = self.displays.isEmpty ? false : available
      }
    }
  }

  /// Popover 每次打开时刷新（显示器热插拔的兜底；正常由系统通知驱动）
  func refreshNow() {
    if !disconnectAvailable {
      disconnectAvailable = ExternalDisplayConnector.shared.isAvailable
    }
    refreshDisplays()
    if !displays.isEmpty && !hardwareAvailable && sleepingMode != .disconnected {
      probeHardwareAsync()
    }
  }

  // MARK: - 对外动作

  var isSleeping: Bool { sleepingMode != nil }

  var isDisconnected: Bool { sleepingMode == .disconnected }

  var hasExternalDisplay: Bool { !displays.isEmpty }

  var willUseDisconnect: Bool {
    ExternalDisplayConnectionPolicy.preferredAction(
      softwareOnly: softwareOnly,
      connectorAvailable: disconnectAvailable
    ) == .disconnect
  }

  var canToggle: Bool {
    guard !isWorking else { return false }
    if isSleeping { return true }
    return hasExternalDisplay && builtInDisplayIsMain
  }

  var statusText: String {
    switch sleepingMode {
    case .disconnected: return "已断开（可重连）"
    case .hardware: return "已硬件息屏"
    case .software: return "已遮黑（背光仍亮）"
    case nil: return "已点亮"
    }
  }

  /// 按钮不可用时的原因（UI 直接展示，避免用户不知道为何点不动）
  var blockedReason: String? {
    if !hasExternalDisplay { return "未连接外接显示器" }
    if isWorking { return "正在切换…" }
    if !isSleeping && !builtInDisplayIsMain { return "请先把内建屏设为主显示器" }
    return nil
  }

  var menuTitle: String {
    switch sleepingMode {
    case .disconnected: return "重连外接屏"
    case .hardware, .software: return "点亮外接屏"
    case nil: return willUseDisconnect ? "断开外接屏" : "外接屏息屏"
    }
  }

  func toggle() {
    if isSleeping { wake() } else { sleep() }
  }

  /// 用户点「断开外接屏 / 外接屏息屏」
  func sleep() {
    guard !isSleeping, !isWorking else { return }
    guard !displays.isEmpty else {
      lastMessage = "未检测到外接显示器"
      return
    }
    guard builtInDisplayIsMain else {
      lastMessage = "内建屏不是主显示器，已取消（避免操作后无屏可用）"
      return
    }

    operationGeneration &+= 1
    let generation = operationGeneration
    isWorking = true
    lastMessage = nil

    if willUseDisconnect {
      performSoftwareDisconnect(generation: generation)
    } else {
      performBlackoutAndDDC(generation: generation, fallbackReason: nil)
    }
  }

  /// 用户点「重连外接屏 / 点亮外接屏」
  func wake() {
    guard isSleeping, !isWorking else { return }
    operationGeneration &+= 1
    let generation = operationGeneration
    isWorking = true
    lastMessage = nil

    if sleepingMode == .disconnected {
      performSoftwareReconnect(generation: generation)
      return
    }

    removeOverlays()
    let needHardwareOn = hardwareCommandSent
    hardwareCommandSent = false
    sleepingMode = nil

    guard needHardwareOn else {
      isWorking = false
      Logger.info("ExternalDisplaySleepController: 已撤黑（无硬件指令）", module: "ExternalDisplay")
      return
    }

    ExternalDisplayDDC.shared.setPower(on: true) { [weak self] sent in
      guard let self, generation == self.operationGeneration else { return }
      self.isWorking = false
      if !sent {
        self.lastMessage = self.displays.isEmpty
          ? "未检测到外接通道（显示器可能已断开），若未恢复请按显示器电源键"
          : "点亮指令发送失败，请按显示器电源键"
        Logger.warning("ExternalDisplaySleepController: DDC 点亮失败", module: "ExternalDisplay")
      } else {
        Logger.info("ExternalDisplaySleepController: 已点亮外接屏", module: "ExternalDisplay")
      }
    }
  }

  // MARK: - 软断开 / 重连 / 遮黑实现

  private func performSoftwareDisconnect(generation: Int) {
    let connector = ExternalDisplayConnector.shared
    let targets = collectCurrentExternalIdentities()
    let targetIDs = targets.map { CGDirectDisplayID($0.displayID) }
    guard !targets.isEmpty else {
      isWorking = false
      lastMessage = "未检测到外接显示器"
      return
    }

    // 断开前锁存当前内建主屏的分辨率模式，防止拓扑切回单屏后被 macOS 改回默认缩放
    let builtInID = connector.activeBuiltInMainDisplayID()
    let savedBuiltInMode = builtInID.flatMap { connector.captureDisplayMode(for: $0) }
    preservedBuiltInDisplayID = builtInID
    preservedBuiltInMode = savedBuiltInMode

    // 先写入断开台账与持久化标记，避免同步触发 didChangeScreenParametersNotification 时状态未就位
    disconnectedRecords = targets
    saveDisconnectedRecords(targets)
    sleepingMode = .disconnected
    refreshDisplays()

    let committed = connector.setDisplays(targetIDs, enabled: false)
    let onlineAfter = connector.onlineDisplayIDs()
    let anyStillOnline = targetIDs.contains { onlineAfter.contains($0) }

    guard committed, !anyStillOnline else {
      Logger.warning(
        "ExternalDisplaySleepController: 软件断开未生效（committed=\(committed), stillOnline=\(anyStillOnline)），自动回退遮黑",
        module: "ExternalDisplay"
      )
      disconnectedRecords = []
      preservedBuiltInDisplayID = nil
      preservedBuiltInMode = nil
      clearDisconnectedRecords()
      sleepingMode = nil
      refreshDisplays()
      performBlackoutAndDDC(generation: generation, fallbackReason: "软件断开未生效，已自动切换遮黑模式")
      return
    }

    // 立即把被系统单屏预设改写的主屏分辨率拉回断开前模式
    if let builtInID, let savedBuiltInMode {
      _ = connector.restoreDisplayModeIfNeeded(savedBuiltInMode, on: builtInID)
    }

    lastMessage = "已断开外接屏（窗口已回到内建屏）"
    Logger.info("ExternalDisplaySleepController: 已软件断开 \(targets.count) 块外接屏 ids=\(targetIDs)", module: "ExternalDisplay")

    // 给 WindowServer 短暂拓扑稳定缓冲，同时复查一次主屏分辨率防止系统异步延迟覆盖
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self, generation == self.operationGeneration, self.sleepingMode == .disconnected else { return }
      if let builtInID = self.preservedBuiltInDisplayID, let saved = self.preservedBuiltInMode {
        _ = ExternalDisplayConnector.shared.restoreDisplayModeIfNeeded(saved, on: builtInID)
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, generation == self.operationGeneration else { return }
      if self.sleepingMode == .disconnected,
         let builtInID = self.preservedBuiltInDisplayID,
         let saved = self.preservedBuiltInMode {
        _ = ExternalDisplayConnector.shared.restoreDisplayModeIfNeeded(saved, on: builtInID)
      }
      self.isWorking = false
    }
  }

  private func performSoftwareReconnect(generation: Int) {
    let records = disconnectedRecords
    let connector = ExternalDisplayConnector.shared
    let onlineBefore = connector.onlineDisplayIDs()
    let snapshots = connector.externalDisplaySnapshots(knownNames: knownNameMap(from: records))
    let targetIDs = ExternalDisplayConnectionPolicy.reconnectTargetIDs(
      recorded: records,
      onlineIDs: onlineBefore,
      cgsSnapshots: snapshots
    ).map { CGDirectDisplayID($0) }

    guard !targetIDs.isEmpty else {
      disconnectedRecords = []
      clearDisconnectedRecords()
      sleepingMode = nil
      isWorking = false
      refreshDisplays()
      Logger.info("ExternalDisplaySleepController: 目标外接屏已在线或已物理拔出，收口断开状态", module: "ExternalDisplay")
      return
    }

    let committed = connector.setDisplays(targetIDs, enabled: true)
    if !committed {
      isWorking = false
      lastMessage = "重连指令失败，请尝试重新插拔线材或在「系统设置 → 显示器」按住 ⌥ 点检测显示器"
      Logger.warning("ExternalDisplaySleepController: 软件重连事务提交失败 ids=\(targetIDs)", module: "ExternalDisplay")
      return
    }

    // 验证重连结果（部分显示器唤醒握手耗时约 0.5–1.5s）
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
      guard let self, generation == self.operationGeneration else { return }
      let onlineNow = ExternalDisplayConnector.shared.onlineDisplayIDs()
      let anyRestored = targetIDs.contains { onlineNow.contains($0) }
      self.isWorking = false
      if anyRestored || !self.onlineExternalDisplayIDsFromNSScreen().isEmpty {
        if let builtInID = self.preservedBuiltInDisplayID, let saved = self.preservedBuiltInMode {
          _ = ExternalDisplayConnector.shared.restoreDisplayModeIfNeeded(saved, on: builtInID)
        }
        self.disconnectedRecords = []
        self.preservedBuiltInDisplayID = nil
        self.preservedBuiltInMode = nil
        self.clearDisconnectedRecords()
        self.sleepingMode = nil
        self.lastMessage = nil
        self.refreshDisplays()
        self.probeHardwareAsync()
        Logger.info("ExternalDisplaySleepController: 外接屏重连成功 ids=\(targetIDs)", module: "ExternalDisplay")
      } else {
        // 检查是否物理还在但未上线
        let postSnapshots = ExternalDisplayConnector.shared.externalDisplaySnapshots()
        let stillAttached = targetIDs.contains { id in
          postSnapshots.first(where: { $0.displayID == id })?.isPhysicalHardwarePresent == true
        }
        if stillAttached {
          self.lastMessage = "显示器未响应唤醒，可再点一次「重连外接屏」或重插线材"
        } else {
          self.disconnectedRecords = []
          self.preservedBuiltInDisplayID = nil
          self.preservedBuiltInMode = nil
          self.clearDisconnectedRecords()
          self.sleepingMode = nil
          self.refreshDisplays()
          self.lastMessage = "未检测到外接显示器（线材可能已拔出）"
        }
      }
    }
  }

  private func performBlackoutAndDDC(generation: Int, fallbackReason: String?) {
    hardwareCommandSent = false
    sleepingMode = .software
    installOverlays()
    Logger.info("ExternalDisplaySleepController: 遮黑已铺（\(overlays.count) 块）", module: "ExternalDisplay")

    guard !softwareOnly else {
      isWorking = false
      lastMessage = fallbackReason ?? "已遮黑（仅遮黑模式）"
      return
    }
    guard hardwareAvailable else {
      isWorking = false
      lastMessage = fallbackReason ?? "已遮黑（未检测到 DDC 硬件通道）"
      return
    }

    ExternalDisplayDDC.shared.setPower(on: false) { [weak self] sent in
      guard let self, generation == self.operationGeneration else { return }
      guard sent else {
        self.isWorking = false
        self.lastMessage = fallbackReason ?? "DDC 指令发送失败，已用全黑窗口遮住外接屏"
        return
      }
      self.hardwareCommandSent = true
      ExternalDisplayDDC.shared.readPower { [weak self] value in
        guard let self, generation == self.operationGeneration else { return }
        self.isWorking = false
        if let value, value == ExternalDisplayDDCPacket.powerOffValue || value == 0x0005 {
          self.sleepingMode = .hardware
          self.lastMessage = fallbackReason ?? "外接屏已硬件息屏"
        } else {
          self.lastMessage = fallbackReason ?? "已遮黑（显示器未回报电源状态）"
        }
      }
    }
  }

  // MARK: - 系统生命周期与自愈

  /// 退出 / SIGTERM / 系统睡眠前：同步恢复软断开连接或点亮 DDC，避免进程消失后留下黑屏/断屏
  func restoreBeforeTermination() {
    operationGeneration &+= 1
    removeOverlays()

    if sleepingMode == .disconnected || !disconnectedRecords.isEmpty {
      let connector = ExternalDisplayConnector.shared
      let online = connector.onlineDisplayIDs()
      let snapshots = connector.externalDisplaySnapshots()
      let targetIDs = ExternalDisplayConnectionPolicy.reconnectTargetIDs(
        recorded: disconnectedRecords,
        onlineIDs: online,
        cgsSnapshots: snapshots
      ).map { CGDirectDisplayID($0) }
      if !targetIDs.isEmpty {
        _ = connector.setDisplays(targetIDs, enabled: true)
      }
      disconnectedRecords = []
      preservedBuiltInDisplayID = nil
      preservedBuiltInMode = nil
      clearDisconnectedRecords()
    }

    if hardwareCommandSent {
      _ = ExternalDisplayDDC.shared.setPowerSynchronously(on: true)
      hardwareCommandSent = false
    }

    sleepingMode = nil
    isWorking = false
    lastMessage = nil
  }

  func handleSystemWillSleep() {
    restoreBeforeTermination()
  }

  private func recoverPersistedDisconnectedDisplaysIfNeeded() {
    let persisted = loadDisconnectedRecords()
    guard !persisted.isEmpty else { return }
    clearDisconnectedRecords()
    guard disconnectAvailable else { return }

    let connector = ExternalDisplayConnector.shared
    let online = connector.onlineDisplayIDs()
    let snapshots = connector.externalDisplaySnapshots()
    let recoveryIDs = ExternalDisplayConnectionPolicy.startupRecoveryIDs(
      persisted: persisted,
      onlineIDs: online,
      cgsSnapshots: snapshots
    ).map { CGDirectDisplayID($0) }

    guard !recoveryIDs.isEmpty else { return }
    let ok = connector.setDisplays(recoveryIDs, enabled: true)
    Logger.info("ExternalDisplaySleepController: 启动自愈恢复上次未重连外接屏 ids=\(recoveryIDs) ok=\(ok)", module: "ExternalDisplay")
  }

  // MARK: - 屏幕枚举与对账

  @objc private func handleScreenChange() {
    if sleepingMode == .disconnected {
      let connector = ExternalDisplayConnector.shared
      let online = connector.onlineDisplayIDs()
      let snapshots = connector.externalDisplaySnapshots(knownNames: knownNameMap(from: disconnectedRecords))
      let outcome = ExternalDisplayConnectionPolicy.reconcileDisconnected(
        recorded: disconnectedRecords,
        onlineIDs: online,
        cgsSnapshots: snapshots
      )

      disconnectedRecords = outcome.remainingDisconnected
      if disconnectedRecords.isEmpty {
        preservedBuiltInDisplayID = nil
        preservedBuiltInMode = nil
        clearDisconnectedRecords()
        sleepingMode = nil
        if !outcome.physicallyUnplugged.isEmpty && outcome.cameBackOnline.isEmpty {
          lastMessage = "外接显示器已物理拔出"
        } else {
          lastMessage = nil
        }
      } else {
        saveDisconnectedRecords(disconnectedRecords)
      }

      refreshDisplays()
      if sleepingMode == nil {
        probeHardwareAsync()
      }
      return
    }

    refreshDisplays()
    probeHardwareAsync()
    if isSleeping {
      if displays.isEmpty {
        removeOverlays()
        if !hardwareCommandSent {
          sleepingMode = nil
          lastMessage = nil
        } else {
          lastMessage = "外接显示器已休眠或断开；如仍黑屏可点击「点亮外接屏」"
        }
      } else {
        installOverlays()
      }
    }
  }

  private func refreshDisplays() {
    let onlineInfos: [DisplayInfo] = NSScreen.screens.compactMap { screen in
      guard let id = displayID(for: screen), CGDisplayIsBuiltin(id) == 0 else { return nil }
      guard CGDisplayIsOnline(id) != 0 || CGDisplayIsActive(id) != 0 else { return nil }
      let name = screen.localizedName.isEmpty ? "外接显示器" : screen.localizedName
      return DisplayInfo(
        id: id,
        name: name,
        pixelWidth: Int(CGDisplayPixelsWide(id)),
        pixelHeight: Int(CGDisplayPixelsHigh(id))
      )
    }

    if sleepingMode == .disconnected && onlineInfos.isEmpty && !disconnectedRecords.isEmpty {
      displays = disconnectedRecords.map {
        DisplayInfo(id: CGDirectDisplayID($0.displayID), name: $0.name, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight)
      }
    } else {
      displays = onlineInfos
    }
    builtInDisplayIsMain = hasActiveBuiltInMainDisplay()
  }

  private func collectCurrentExternalIdentities() -> [ExternalDisplayIdentity] {
    NSScreen.screens.compactMap { screen in
      guard let id = displayID(for: screen), CGDisplayIsBuiltin(id) == 0 else { return nil }
      guard CGDisplayIsOnline(id) != 0 || CGDisplayIsActive(id) != 0 else { return nil }
      let name = screen.localizedName.isEmpty ? "外接显示器" : screen.localizedName
      return ExternalDisplayIdentity(
        displayID: id,
        vendorNumber: CGDisplayVendorNumber(id),
        modelNumber: CGDisplayModelNumber(id),
        serialNumber: CGDisplaySerialNumber(id),
        unitNumber: CGDisplayUnitNumber(id),
        name: name,
        pixelWidth: Int(CGDisplayPixelsWide(id)),
        pixelHeight: Int(CGDisplayPixelsHigh(id))
      )
    }
  }

  private func onlineExternalDisplayIDsFromNSScreen() -> [CGDirectDisplayID] {
    NSScreen.screens.compactMap { screen in
      guard let id = displayID(for: screen), CGDisplayIsBuiltin(id) == 0 else { return nil }
      return (CGDisplayIsOnline(id) != 0 || CGDisplayIsActive(id) != 0) ? id : nil
    }
  }

  private func knownNameMap(from records: [ExternalDisplayIdentity]) -> [CGDirectDisplayID: String] {
    Dictionary(
      records.map { (CGDirectDisplayID($0.displayID), $0.name) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  /// 内建屏必须在线、活动且是主显示器：这样菜单栏一定还在用户眼前，
  /// 外接屏被断开/遮黑后仍能点菜单栏恢复。
  private func hasActiveBuiltInMainDisplay() -> Bool {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    guard count > 0 else { return false }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetOnlineDisplayList(count, &ids, &count)
    return ids.contains { id in
      CGDisplayIsBuiltin(id) != 0
        && CGDisplayIsActive(id) != 0
        && CGDisplayIsMain(id) != 0
    }
  }

  private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
    guard let number = screen.deviceDescription[
      NSDeviceDescriptionKey("NSScreenNumber")
    ] as? NSNumber else { return nil }
    return CGDirectDisplayID(number.uint32Value)
  }

  // MARK: - 持久化（异常退出自愈）

  private func saveDisconnectedRecords(_ records: [ExternalDisplayIdentity]) {
    guard let data = try? JSONEncoder().encode(records) else { return }
    UserDefaults.standard.set(data, forKey: AppSettings.externalDisplayDisconnectedRecords)
  }

  private func loadDisconnectedRecords() -> [ExternalDisplayIdentity] {
    guard let data = UserDefaults.standard.data(forKey: AppSettings.externalDisplayDisconnectedRecords) else {
      return []
    }
    return (try? JSONDecoder().decode([ExternalDisplayIdentity].self, from: data)) ?? []
  }

  private func clearDisconnectedRecords() {
    UserDefaults.standard.removeObject(forKey: AppSettings.externalDisplayDisconnectedRecords)
  }

  // MARK: - 公开遮黑兜底

  private func installOverlays() {
    removeOverlays()
    guard sleepingMode == .software || sleepingMode == .hardware else { return }

    for screen in NSScreen.screens {
      guard let id = displayID(for: screen), CGDisplayIsBuiltin(id) == 0 else { continue }
      let window = ExternalDisplayBlackoutWindow(
        contentRect: screen.frame,
        styleMask: .borderless,
        backing: .buffered,
        defer: false
      )
      window.isReleasedWhenClosed = false
      window.backgroundColor = .black
      window.isOpaque = true
      window.hasShadow = false            // 红线：透明/覆盖窗带阴影会在 1x 外接屏露灰边
      window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
      window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
      window.animationBehavior = .none
      window.ignoresMouseEvents = false
      window.contentView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
      window.setFrame(screen.frame, display: false)
      window.orderFrontRegardless()
      overlays[id] = window
    }
  }

  private func removeOverlays() {
    for window in overlays.values {
      window.orderOut(nil)
      window.close()
    }
    overlays.removeAll()
  }
}

/// 全黑遮罩窗：不抢焦点、不参与窗口循环，只负责吞掉外接屏上的所有绘制
private final class ExternalDisplayBlackoutWindow: NSWindow {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
