// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardMonitor.swift
// 低功耗混合剪贴板监听（公开 API + 切应用补查 + 阶梯退避 + 锁屏停表 + 一次性键鼠唤醒哨兵）
//
// 绝对不使用私有 API（规避 2026-10-19 _CFPasteboardCache 读取通道损坏教训）。
// 模块关闭时调用 stop() 释放全部 timer、哨兵与 WorkspaceLifecycleHub 租约，实现零驻留。

import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

final class ClipboardMonitor {

  private let settingsService: SettingsService
  private let store: ClipboardStore

  private var timer: DispatchSourceTimer?
  private var currentTier: ClipboardPollingTier = .paused
  private var isRunning = false
  private var isSleepingOrLocked = false
  private var lastChangeCount: Int = NSPasteboard.general.changeCount

  /// 仅当亮屏深度闲置停表（> 90s 无操作）期间挂起的一次性键鼠唤醒哨兵：
  /// 一旦用户回到同一应用点击右键或按下按键（如 ⌘C），立即触发唤醒并自注销，
  /// 活跃期和休眠期绝对不挂载。
  private var wakeSentinelMonitor: Any?
  private var delayedCheckWork: DispatchWorkItem?

  /// 刚收录后通知外层
  var onCaptured: ((ClipboardItem) -> Void)?

  init(settingsService: SettingsService, store: ClipboardStore) {
    self.settingsService = settingsService
    self.store = store
  }

  deinit {
    stop()
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    isSleepingOrLocked = false
    lastChangeCount = NSPasteboard.general.changeCount

    WorkspaceLifecycleHub.shared.acquireAppActivation(owner: "clipboard.monitor") { [weak self] _ in
      self?.handleUserSignal(delayFollowUp: false)
    }
    WorkspaceLifecycleHub.shared.acquireSleepWake(
      owner: "clipboard.monitor",
      onWillSleep: { [weak self] in self?.setSleeping(true) },
      onDidWake: { [weak self] in self?.setSleeping(false) },
      onScreensDidSleep: { [weak self] in self?.setSleeping(true) },
      onScreensDidWake: { [weak self] in self?.setSleeping(false) }
    )

    reconfigureTimer()
    Logger.info("剪贴板低功耗监测已启动", module: "Clipboard")
  }

  func stop() {
    guard isRunning else { return }
    isRunning = false
    delayedCheckWork?.cancel()
    delayedCheckWork = nil
    removeWakeSentinel()
    cancelTimer()
    currentTier = .paused
    WorkspaceLifecycleHub.shared.releaseAll(ownerPrefix: "clipboard")
    Logger.info("剪贴板监测已停止，共用租约已释放", module: "Clipboard")
  }

  /// 外部信号（切应用 / 呼出快捷键）：立即核对一次剪贴板并在需要时重启活跃档计时器
  func checkNow() {
    guard isRunning else { return }
    handleUserSignal(delayFollowUp: false)
  }

  /// 当收录类型开关（文本/链接/图片）变化时刷新监测档位
  func refreshPolicy() {
    guard isRunning else { return }
    reconfigureTimer()
  }

  // MARK: - Private Lifecycle

  private func setSleeping(_ sleeping: Bool) {
    isSleepingOrLocked = sleeping
    if sleeping {
      delayedCheckWork?.cancel()
      delayedCheckWork = nil
      removeWakeSentinel()
      cancelTimer()
      currentTier = .paused
    } else if isRunning {
      pollPasteboardIfNeeded()
      reconfigureTimer()
    }
  }

  private func handleUserSignal(delayFollowUp: Bool) {
    guard isRunning, !isSleepingOrLocked else { return }
    removeWakeSentinel()
    pollPasteboardIfNeeded()
    reconfigureTimer()

    if delayFollowUp {
      // 键鼠刚按下瞬间，目标应用往往在随后数十毫秒才把数据写入剪贴板
      delayedCheckWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.isRunning, !self.isSleepingOrLocked else { return }
        self.pollPasteboardIfNeeded()
        self.reconfigureTimer()
      }
      delayedCheckWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }
  }

  private func reconfigureTimer() {
    let anyKind = settingsService.enableClipboardText
      || settingsService.enableClipboardLinks
      || settingsService.enableClipboardImages
    let idleSeconds = secondsSinceLastInput()
    let desired = ClipboardPollingPolicy.nextTier(
      isModuleEnabled: settingsService.enableClipboard,
      isPaused: settingsService.isPaused,
      isSleepingOrLocked: isSleepingOrLocked,
      hasAnyKindEnabled: anyKind,
      secondsSinceLastUserInput: idleSeconds
    )

    if desired == .paused {
      cancelTimer()
      currentTier = .paused
      // 若停表仅仅是因为用户亮屏静坐 > 90s（非关闭、非暂停、非休眠），
      // 挂载一次性哨兵，保证用户回来在同一窗口直接 ⌘C 或右键复制也能 0ms 醒来！
      let canWakeOnInput = settingsService.enableClipboard
        && !settingsService.isPaused
        && !isSleepingOrLocked
        && anyKind
      if canWakeOnInput {
        installWakeSentinelIfNeeded()
      } else {
        removeWakeSentinel()
      }
      return
    }

    // 处于活跃/退避档位时不需要键鼠哨兵
    removeWakeSentinel()

    guard desired != currentTier || timer == nil else { return }
    currentTier = desired
    cancelTimer()

    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(
      deadline: .now() + desired.interval,
      repeating: desired.interval,
      leeway: .milliseconds(Int(desired.leeway * 1000))
    )
    t.setEventHandler { [weak self] in
      self?.onTimerTick()
    }
    t.resume()
    timer = t
  }

  private func installWakeSentinelIfNeeded() {
    guard wakeSentinelMonitor == nil else { return }
    // 不监听 mouseMoved，仅一次性监听按键与点击，唤醒后立即自我销毁
    wakeSentinelMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown, .keyDown]
    ) { [weak self] _ in
      self?.handleUserSignal(delayFollowUp: true)
    }
  }

  private func removeWakeSentinel() {
    if let monitor = wakeSentinelMonitor {
      NSEvent.removeMonitor(monitor)
      wakeSentinelMonitor = nil
    }
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
  }

  private func onTimerTick() {
    guard isRunning else { return }
    pollPasteboardIfNeeded()
    reconfigureTimer()
  }

  /// 通过公开 CGEventSource API 查询系统距上次键鼠输入的空闲秒数（无需挂 EventTap）
  private func secondsSinceLastInput() -> TimeInterval {
    let eventTypes: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
    var minimum = TimeInterval.greatestFiniteMagnitude
    for type in eventTypes {
      let elapsed = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
      if elapsed < minimum {
        minimum = elapsed
      }
    }
    return minimum
  }

  // MARK: - Pasteboard Inspection

  private func pollPasteboardIfNeeded() {
    let pb = NSPasteboard.general
    let count = pb.changeCount
    guard count != lastChangeCount else { return }
    lastChangeCount = count

    let items = pb.pasteboardItems ?? []
    let typeMatrix = items.map { $0.types.map(\.rawValue) }
    let hasImage = pb.availableType(from: [.png, .tiff]) != nil
    let plainText = pb.string(forType: .string)

    let fileExt: String? = {
      guard let urlStr = pb.string(forType: .fileURL), let url = URL(string: urlStr) else {
        return nil
      }
      return url.pathExtension
    }()

    var imageType: NSPasteboard.PasteboardType?
    var rawImageData: Data?
    if hasImage, let matchedType = pb.availableType(from: [.png, .tiff]) {
      imageType = matchedType
      rawImageData = pb.data(forType: matchedType)
    }

    let decision = ClipboardFilterPolicy.classify(
      isSecureInputEnabled: IsSecureEventInputEnabled(),
      itemTypeIdentifiers: typeMatrix,
      plainText: plainText,
      hasImageRepresentation: hasImage,
      imageByteCount: rawImageData?.count ?? 0,
      textEnabled: settingsService.enableClipboardText,
      linksEnabled: settingsService.enableClipboardLinks,
      imagesEnabled: settingsService.enableClipboardImages,
      fileURLPathExtension: fileExt
    )

    switch decision {
    case let .ignore(reason):
      Logger.info("剪贴板变更已跳过（changeCount=\(count), reason=\(reason.rawValue)）", module: "Clipboard")
      return

    case let .captureLink(urlText):
      if let item = store.addTextOrLink(urlText, rtfData: nil, isLink: true) {
        Logger.info("剪贴板已收录链接（changeCount=\(count)）", module: "Clipboard")
        onCaptured?(item)
      }

    case let .captureText(rawText):
      let rtfData = extractRTFIfNeeded(from: pb)
      if let item = store.addTextOrLink(rawText, rtfData: rtfData, isLink: false) {
        Logger.info("剪贴板已收录文本（changeCount=\(count), chars=\(rawText.count)）", module: "Clipboard")
        onCaptured?(item)
      }

    case .captureImage:
      guard let imageType, let rawImageData, pb.changeCount == count else { return }
      // 大图 PNG 转码放到后台队列，避免阻塞主线程
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        guard let decoded = Self.normalizePNG(from: rawImageData, type: imageType) else { return }
        DispatchQueue.main.async {
          guard let self, self.isRunning, NSPasteboard.general.changeCount == count else { return }
          if let item = self.store.addImage(pngData: decoded.png, pixelWidth: decoded.width, pixelHeight: decoded.height) {
            Logger.info("剪贴板已收录图片（changeCount=\(count), \(decoded.width)x\(decoded.height)）", module: "Clipboard")
            self.onCaptured?(item)
          }
        }
      }
    }
  }

  private func extractRTFIfNeeded(from pb: NSPasteboard) -> Data? {
    if let rtf = pb.data(forType: .rtf), rtf.count <= 2_000_000 {
      return rtf
    }
    return nil
  }

  private static func normalizePNG(from data: Data, type: NSPasteboard.PasteboardType) -> (png: Data, width: Int, height: Int)? {
    guard let rep = NSBitmapImageRep(data: data),
          rep.pixelsWide > 0,
          rep.pixelsHigh > 0,
          rep.pixelsWide <= 80_000_000 / max(1, rep.pixelsHigh) else {
      return nil
    }
    if type == .png {
      return (data, rep.pixelsWide, rep.pixelsHigh)
    }
    guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return (png, rep.pixelsWide, rep.pixelsHigh)
  }
}
