// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplaySleepController.swift
// 外接屏息屏控制器（DISPLAY-1）
//
// 目标：只让外接显示器息屏，内建屏继续工作（用户 2026-11-12 需求）。
//
// 双路径：
//   ① 首选 DDC/CI 硬件息屏（VCP 0xD6=0x04，保留 DDC 链路可再点亮）；
//   ② DDC 不可用 / 用户开兼容模式时，用公开 API 的全黑覆盖窗把外接屏遮住。
//      遮黑不省电（背光仍亮），但零私有 API、零权限、100% 可回退。
// 息屏时两条路径都先铺遮黑窗，再异步发 DDC：即使显示器不认 DDC，用户看到的一定
// 是黑的；DDC 真断电时遮黑窗在已熄灭的面板后面，无感。
//
// 安全：
//   - 没有「活动的内建屏」时拒绝息屏，避免把唯一屏幕关掉后无法操作；
//   - 退出工具箱、系统睡眠前同步发「点亮」并撤掉遮黑窗；
//   - 显示器热插拔时重建遮黑窗（事件驱动，无 Timer、无轮询）。
//
// 能耗：空闲零 Timer、零轮询；DDC 只在用户点击时走一次串行队列。

import AppKit
import Combine

/// 外接屏息屏控制器（单例；菜单栏、Popover 共用同一状态）
final class ExternalDisplaySleepController: ObservableObject {

  static let shared = ExternalDisplaySleepController()

  // MARK: - 对外状态

  enum SleepingMode: Equatable {
    /// DDC 回读确认面板已断电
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
  @Published private(set) var isWorking = false
  @Published private(set) var lastMessage: String?

  /// 兼容模式：只遮黑，不发送任何 DDC 指令（默认 false）
  @Published var softwareOnly: Bool {
    didSet {
      UserDefaults.standard.set(softwareOnly, forKey: AppSettings.externalDisplaySoftwareOnly)
      if softwareOnly, sleepingMode == .hardware {
        lastMessage = "兼容模式只影响下一次息屏；当前仍是硬件息屏"
      }
    }
  }

  // MARK: - 私有状态

  private var overlays: [CGDirectDisplayID: ExternalDisplayBlackoutWindow] = [:]
  private var builtInDisplayIsMain = false
  private var hardwareCommandSent = false
  private var started = false
  /// 操作世代号：防止「睡眠前 restore」后迟到的 DDC 回调把状态写回 sleeping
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

  /// App 启动时调用一次；只做屏幕枚举 + 一次后台 DDC 探测，无常驻开销。
  func start() {
    guard !started else { return }
    started = true
    refreshDisplays()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleScreenChange),
      name: NSApplication.didChangeScreenParametersNotification,
      object: nil
    )
    probeHardwareAsync()
    Logger.info("ExternalDisplaySleepController: 已启动（外接屏 \(displays.count) 块）", module: "ExternalDisplay")
  }

  private func probeHardwareAsync() {
    guard !displays.isEmpty else {
      hardwareAvailable = false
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
    refreshDisplays()
    if !displays.isEmpty && !hardwareAvailable {
      probeHardwareAsync()
    }
  }

  // MARK: - 对外动作

  var isSleeping: Bool { sleepingMode != nil }

  var hasExternalDisplay: Bool { !displays.isEmpty }

  var canToggle: Bool {
    guard !isWorking else { return false }
    if isSleeping { return true }
    return hasExternalDisplay && builtInDisplayIsMain
  }

  var statusText: String {
    switch sleepingMode {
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

  var menuTitle: String { isSleeping ? "点亮外接屏" : "外接屏息屏" }

  func toggle() {
    if isSleeping { wake() } else { sleep() }
  }

  /// 用户点「息屏」：先铺黑，再尝试 DDC 硬关
  func sleep() {
    guard !isSleeping, !isWorking else { return }
    guard !displays.isEmpty else {
      lastMessage = "未检测到外接显示器"
      return
    }
    guard builtInDisplayIsMain else {
      lastMessage = "内建屏不是主显示器，已取消（避免息屏后菜单栏不可用）"
      return
    }

    isWorking = true
    lastMessage = nil
    hardwareCommandSent = false
    operationGeneration &+= 1
    let generation = operationGeneration
    sleepingMode = .software
    installOverlays()
    Logger.info("ExternalDisplaySleepController: 遮黑已铺（\(overlays.count) 块）", module: "ExternalDisplay")

    guard !softwareOnly else {
      isWorking = false
      lastMessage = "已遮黑（兼容模式）"
      return
    }
    guard hardwareAvailable else {
      isWorking = false
      lastMessage = "已遮黑（未检测到 DDC 硬件通道）"
      return
    }

    ExternalDisplayDDC.shared.setPower(on: false) { [weak self] sent in
      guard let self, generation == self.operationGeneration else { return }
      guard sent else {
        self.isWorking = false
        self.lastMessage = "DDC 指令发送失败，已用全黑窗口遮住外接屏"
        return
      }
      self.hardwareCommandSent = true
      // 回读一次电源态：读到 0x04/0x05 才算「真硬件息屏」，读不到就按遮黑标注
      ExternalDisplayDDC.shared.readPower { [weak self] value in
        guard let self, generation == self.operationGeneration else { return }
        self.isWorking = false
        if let value, value == ExternalDisplayDDCPacket.powerOffValue || value == 0x0005 {
          self.sleepingMode = .hardware
          self.lastMessage = "外接屏已硬件息屏"
        } else {
          self.lastMessage = "已遮黑（显示器未回报电源状态）"
        }
      }
    }
  }

  /// 用户点「点亮」：先撤黑，再补发 DDC 开
  func wake() {
    guard isSleeping, !isWorking else { return }
    isWorking = true
    operationGeneration &+= 1
    let generation = operationGeneration
    removeOverlays()
    lastMessage = nil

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

  // MARK: - 系统生命周期

  /// 退出 / 系统睡眠前：同步点亮 + 撤黑，避免进程消失后留下黑屏
  func restoreBeforeTermination() {
    operationGeneration &+= 1
    removeOverlays()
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

  // MARK: - 屏幕枚举

  @objc private func handleScreenChange() {
    refreshDisplays()
    probeHardwareAsync()
    if isSleeping {
      if displays.isEmpty {
        removeOverlays()
        if !hardwareCommandSent {
          // 纯遮黑模式下外接屏已断开，直接收口息屏状态
          sleepingMode = nil
          lastMessage = nil
        } else {
          // 硬件息屏下部分显示器会断链；保留点亮入口以便重发唤醒指令
          lastMessage = "外接显示器已休眠或断开；如仍黑屏可点击「点亮外接屏」"
        }
      } else {
        installOverlays()
      }
    }
  }

  private func refreshDisplays() {
    displays = NSScreen.screens.compactMap { screen in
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
    builtInDisplayIsMain = hasActiveBuiltInMainDisplay()
  }

  /// 内建屏必须在线、活动且是主显示器：这样菜单栏一定还在用户眼前，
  /// 外接屏被遮黑后仍能点菜单栏「点亮外接屏」。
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

  // MARK: - 公开遮黑兜底

  private func installOverlays() {
    removeOverlays()
    guard isSleeping else { return }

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
