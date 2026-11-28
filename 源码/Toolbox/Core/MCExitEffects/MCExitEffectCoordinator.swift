// Copyright 2026 Toolbox. All rights reserved.
//
// MCExitEffectCoordinator.swift
// 调度中心关窗 Metal 特效总协调器：
// 串联「先隐藏悬浮胶囊 → 按需单窗抓帧 → 首帧盖住缩略图播特效 → 立即执行关闭/退出」。

import AppKit

final class MCExitEffectCoordinator {
  static let shared = MCExitEffectCoordinator()

  private let library = MCExitEffectLibrary.shared
  private let overlay = MCExitOverlayController()
  private let snapshots = MCExitSnapshotBridge()

  weak var settingsService: SettingsService?

  private var lastPlayedID: String?
  private var inFlightWindowIDs: Set<CGWindowID> = []

  private init() {}

  /// 首次进入调度中心或开启设置页时按需编译内置特效并预热面板（零常驻后台开销）。
  func prepareIfNeeded() {
    guard MCExitRenderer.shared.isAvailable else { return }
    library.ensureLoaded()
    overlay.prewarmIfNeeded()
  }

  /// 为调度中心悬停窗口播放关窗/退应用特效，随后执行真实关闭动作。
  func playCloseEffectThenExecute(
    hover: HoverWindow,
    isQuit: Bool,
    clickCGPoint: CGPoint? = nil,
    execute: @escaping () -> Void
  ) {
    assert(Thread.isMainThread, "MCExitEffectCoordinator must be called on main thread")

    guard shouldPlay(for: hover) else {
      execute()
      return
    }

    let event: MCExitEventKind = isQuit ? .quit : .close
    let readyIDs = library.readyEffectIDs(for: event)
    let preferredID = settingsService?.mcCloseEffectID ?? MCExitEffectPolicy.randomEffectID
    guard let chosenID = MCExitEffectPolicy.selectEffectID(
            preferredID: preferredID,
            readyIDs: readyIDs,
            lastPlayedID: lastPlayedID
          ),
          let effect = library.effect(id: chosenID),
          effect.isReady else {
      execute()
      return
    }

    // 防止连续双击/连击同一窗口导致重叠抓帧与重复关窗
    if hover.windowID > 0 {
      guard !inFlightWindowIDs.contains(hover.windowID) else { return }
      inFlightWindowIDs.insert(hover.windowID)
    }

    let cursorCG = clickCGPoint ?? CGWindowHelpers.flippedPointToCG(NSEvent.mouseLocation)
    let speed = settingsService?.mcCloseEffectSpeed ?? MCExitEffectPolicy.defaultSpeed
    let targetScreen = screenForCGFrame(hover.bounds)
    let scale = targetScreen?.backingScaleFactor ?? 2.0
    let cornerRadius: CGFloat = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 12 : 8

    snapshots.captureWindowTexture(windowID: hover.windowID, timeout: 0.12) { [weak self] capturedTexture in
      guard let self else {
        execute()
        return
      }
      if hover.windowID > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
          self?.inFlightWindowIDs.remove(hover.windowID)
        }
      }

      let texture: MTLTexture?
      let hasSnapshot: Bool
      if let capturedTexture {
        texture = capturedTexture
        hasSnapshot = true
      } else {
        let icon = NSRunningApplication(processIdentifier: hover.pid)?.icon
        let title = (hover.windowName?.isEmpty == false ? hover.windowName : hover.ownerName)
        texture = MCExitRenderer.shared.makePlaceholderTexture(
          size: hover.bounds.size,
          scale: scale,
          icon: icon,
          title: title,
          cornerRadius: cornerRadius
        )
        hasSnapshot = false
      }

      self.lastPlayedID = effect.id
      let job = MCExitOverlayJob(
        effect: effect,
        event: event,
        cgFrame: hover.bounds,
        texture: texture,
        hasSnapshot: hasSnapshot,
        cursorCG: cursorCG,
        cornerRadius: cornerRadius,
        speed: speed,
        shadow: false
      )
      // 先覆盖首帧再触发真关窗，避免 MC 重排露出空白残帧
      self.overlay.play(job)
      Logger.info("MCExit play effect=\(effect.id) wid=\(hover.windowID) snap=\(hasSnapshot) bounds=\(hover.bounds)", module: "MCExit")
      execute()
    }
  }

  /// 在屏幕中央演示当前选中的特效（设置面板「测试预览」按钮调用）。
  func previewEffect() {
    prepareIfNeeded()
    let readyIDs = library.readyEffectIDs(for: .close)
    let preferredID = settingsService?.mcCloseEffectID ?? MCExitEffectPolicy.randomEffectID
    guard let chosenID = MCExitEffectPolicy.selectEffectID(
            preferredID: preferredID,
            readyIDs: readyIDs,
            lastPlayedID: lastPlayedID
          ),
          let effect = library.effect(id: chosenID),
          effect.isReady,
          let screen = NSScreen.main else { return }

    let size = CGSize(width: 560, height: 360)
    let vf = screen.visibleFrame
    let ak = CGRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height)
    let cgFrame = CGWindowHelpers.flippedRectToCG(ak)
    let corner: CGFloat = 14
    guard let tex = MCExitRenderer.shared.makeDemoWindowTexture(
      size: size,
      scale: screen.backingScaleFactor,
      cornerRadius: corner
    ) else { return }

    lastPlayedID = effect.id
    let speed = settingsService?.mcCloseEffectSpeed ?? MCExitEffectPolicy.defaultSpeed
    let cursorCG = CGPoint(x: cgFrame.minX + 24, y: cgFrame.minY + 22)
    let job = MCExitOverlayJob(
      effect: effect,
      event: .close,
      cgFrame: cgFrame,
      texture: tex,
      hasSnapshot: true,
      cursorCG: cursorCG,
      cornerRadius: corner,
      speed: speed,
      shadow: true
    )
    overlay.play(job)
  }

  func stopAll() {
    overlay.stopAll()
  }

  private func shouldPlay(for hover: HoverWindow) -> Bool {
    guard settingsService?.enableMCCloseEffect ?? true else { return false }
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
    guard MCExitRenderer.shared.isAvailable else { return false }
    guard hover.bounds.width >= MCExitEffectPolicy.minWindowSide,
          hover.bounds.height >= MCExitEffectPolicy.minWindowSide else { return false }
    return true
  }

  private func screenForCGFrame(_ cgFrame: CGRect) -> NSScreen? {
    let ak = CGWindowHelpers.cgRectToFlipped(cgFrame)
    let center = CGPoint(x: ak.midX, y: ak.midY)
    return NSScreen.screens.first(where: { $0.frame.contains(center) })
      ?? NSScreen.screens.first(where: { $0.frame.intersects(ak) })
      ?? NSScreen.main
  }
}
