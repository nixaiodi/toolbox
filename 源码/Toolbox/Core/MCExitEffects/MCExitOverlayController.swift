// Copyright 2026 Toolbox. All rights reserved.
// Derived in part from Exit (https://github.com/kadaliao/exit), MIT License.
//
// MCExitOverlayController.swift
// 调度中心专用 Metal 覆盖面板池：使用 .screenSaver 层级盖过 MC 缩略图，
// 零阴影、跨屏同步 backingScale、播完即暂停并隐身。

import AppKit
import Metal
import MetalKit
import QuartzCore

struct MCExitOverlayJob {
  let effect: MCExitEffect
  let event: MCExitEventKind
  /// 目标矩形（CG 全局坐标系，左上角原点）
  let cgFrame: CGRect
  let texture: MTLTexture?
  let hasSnapshot: Bool
  /// 触发时光标位置（CG 全局坐标系，左上角原点）
  let cursorCG: CGPoint
  let cornerRadius: CGFloat
  let speed: Double
  let shadow: Bool
}

/// 穿透点击、无焦点的单次动效面板。
private final class MCExitOverlayPanel: NSPanel, MTKViewDelegate {
  private let mtkView: MTKView
  private var job: MCExitOverlayJob?
  private var pipeline: MTLRenderPipelineState?
  private var uniforms = MCExitUniforms()
  private var startTime: CFTimeInterval = 0
  private var duration: Double = 0.6

  var onFinish: ((MCExitOverlayPanel) -> Void)?

  init?(device: MTLDevice) {
    let view = MTKView(frame: .zero, device: device)
    self.mtkView = view
    super.init(
      contentRect: CGRect(x: 0, y: 0, width: 10, height: 10),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    // 工具箱实测：level <= 35 会被 MC 压在下面；.screenSaver 可稳稳盖住 MC 缩略图，
    // 且不会触发 MCOverlayWindowPolicy 的宿主 layer 2...19 判据。
    level = .screenSaver
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    sharingType = .readOnly
    collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

    mtkView.colorPixelFormat = .bgra8Unorm
    mtkView.framebufferOnly = true
    mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    mtkView.layer?.isOpaque = false
    if let metalLayer = mtkView.layer as? CAMetalLayer {
      metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    }
    mtkView.autoResizeDrawable = false
    mtkView.isPaused = true
    mtkView.enableSetNeedsDisplay = false
    mtkView.delegate = self
    contentView = mtkView
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  func play(_ job: MCExitOverlayJob) {
    guard let pipeline = job.effect.pipeline else { return }
    let winAK = CGWindowHelpers.cgRectToFlipped(job.cgFrame)
    let winCenter = CGPoint(x: winAK.midX, y: winAK.midY)
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(winCenter) })
      ?? NSScreen.screens.first(where: { $0.frame.intersects(winAK) })
      ?? NSScreen.main else { return }

    guard let canvasAK = MCExitEffectPolicy.canvasFrame(
      windowAppKitFrame: winAK,
      screenFrame: screen.frame,
      padding: job.effect.meta.padding
    ) else { return }

    let scale = screen.backingScaleFactor
    let effectiveDuration = MCExitEffectPolicy.effectiveDuration(
      baseDuration: job.effect.meta.duration,
      speed: job.speed
    )

    self.job = job
    self.pipeline = pipeline
    self.duration = effectiveDuration

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    setFrame(canvasAK, display: false)
    CATransaction.commit()

    WindowBackingScale.apply(self, for: screen)
    mtkView.frame = CGRect(origin: .zero, size: canvasAK.size)
    mtkView.drawableSize = CGSize(width: canvasAK.width * scale, height: canvasAK.height * scale)
    mtkView.preferredFramesPerSecond = screen.maximumFramesPerSecond

    let cursorAK = CGWindowHelpers.cgToFlipped(job.cursorCG)
    var accentRGBA = SIMD4<Float>(0.039, 0.518, 1.0, 1)
    if let accent = ToolboxGlassTheme.accentBlue.usingColorSpace(.sRGB) {
      accentRGBA = SIMD4(
        Float(accent.redComponent),
        Float(accent.greenComponent),
        Float(accent.blueComponent),
        1
      )
    }

    uniforms = MCExitEffectPolicy.makeUniforms(
      windowAppKitFrame: winAK,
      canvasAppKitFrame: canvasAK,
      cursorAppKitPoint: cursorAK,
      scale: scale,
      duration: effectiveDuration,
      event: job.event,
      hasSnapshot: job.hasSnapshot,
      cornerRadius: job.cornerRadius,
      accentRGBA: accentRGBA,
      seed: Float.random(in: 0..<1),
      shadow: job.shadow
    )

    startTime = CACurrentMediaTime()
    alphaValue = 1
    orderFrontRegardless()
    // 立即同步绘制首帧，确保在系统销毁/重排窗口之前已无闪烁覆盖原位置
    mtkView.draw()
    mtkView.isPaused = false
  }

  func stop() {
    mtkView.isPaused = true
    orderOut(nil)
    job = nil
    pipeline = nil
    onFinish?(self)
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

  func draw(in view: MTKView) {
    guard let job, let pipeline else { return }
    if !job.effect.isReady {
      stop()
      return
    }
    let elapsed = CACurrentMediaTime() - startTime
    let progress = elapsed / duration
    if progress >= 1.0 {
      stop()
      return
    }
    guard let queue = MCExitRenderer.shared.queue,
          let pass = view.currentRenderPassDescriptor,
          let drawable = view.currentDrawable,
          let cb = queue.makeCommandBuffer() else { return }

    uniforms.progress = Float(progress)
    uniforms.time = Float(elapsed)
    MCExitRenderer.shared.encode(
      pipeline,
      uniforms: uniforms,
      texture: job.texture,
      pass: pass,
      commandBuffer: cb
    )
    MCExitEffectGuard.watch(cb, effect: job.effect)
    cb.present(drawable)
    cb.commit()
  }
}

/// 面板池管理器：按需预热 1 个面板，并发关闭多个窗口时最多扩展复用 4 个，播完全部暂停。
final class MCExitOverlayController {
  private var idle: [MCExitOverlayPanel] = []
  private var active: [MCExitOverlayPanel] = []
  private var warmedUp = false

  func prewarmIfNeeded() {
    guard !warmedUp, let device = MCExitRenderer.shared.device else { return }
    warmedUp = true
    guard idle.isEmpty, let panel = makePanel(device: device) else { return }
    panel.setFrame(CGRect(x: -20000, y: -20000, width: 4, height: 4), display: false)
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    panel.orderOut(nil)
    idle.append(panel)
  }

  func play(_ job: MCExitOverlayJob) {
    guard let device = MCExitRenderer.shared.device else { return }
    guard let panel = idle.popLast() ?? makePanel(device: device) else { return }
    active.append(panel)
    panel.play(job)
  }

  func stopAll() {
    for panel in active {
      panel.stop()
    }
  }

  private func makePanel(device: MTLDevice) -> MCExitOverlayPanel? {
    guard let panel = MCExitOverlayPanel(device: device) else { return nil }
    panel.onFinish = { [weak self] finished in
      guard let self else { return }
      self.active.removeAll { $0 === finished }
      if self.idle.count < 4 {
        self.idle.append(finished)
      }
    }
    return panel
  }
}
