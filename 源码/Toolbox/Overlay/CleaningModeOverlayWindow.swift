// Copyright 2026 Toolbox. All rights reserved.
//
// CleaningModeOverlayWindow.swift
// 工具箱 清理模式 HUD 覆盖层窗口（F2）
//
// 锁定反馈：屏幕中上方显示磨砂胶囊 HUD——锁定提示、⌘L 三秒进度环、
// 解锁成功动画与安全输入警告。
// 关键配置：
// - 无边框透明 + ignoresMouseEvents = true（纯展示，擦拭时误点不响应，不抢焦点）
// - level 35（与 HighlightOverlayWindow 同级：高于普通窗口且可被录屏捕获）
// - canJoinAllSpaces + stationary（切换空间/触发调度中心时提示不消失）
// - 进度环 Timer 仅在按住手势进行中存活（最长 3 秒），松手即 invalidate，符合能耗红线

import AppKit
import SwiftUI
import Carbon.HIToolbox

/// HUD 状态模型（控制器在主线程驱动）
final class CleaningModeHUDModel: ObservableObject {
  enum Phase {
    case locked      // 锁定中
    case unlocked    // 手势解锁成功（短暂展示）
    case refused     // 安全输入占用，拒绝开启（短暂展示）
  }

  @Published var phase: Phase = .locked
  /// 进度环进度 0...1；holdActive = false 时归零
  @Published var progress: Double = 0
  @Published var holdActive = false
  /// 安全输入占用警告（锁定被系统临时失效开放）
  @Published var secureWarning = false

  var title: String {
    switch phase {
    case .locked: return "清理模式 · 键盘已锁定"
    case .unlocked: return "已解锁"
    case .refused: return "无法开启清理模式"
    }
  }

  var subtitle: String {
    switch phase {
    case .locked:
      return secureWarning ? "安全输入占用中 · 键盘锁定暂时失效" : "长按 ⌘ L 三秒解锁 · 触控板不受影响"
    case .unlocked:
      return "键盘已恢复"
    case .refused:
      return "检测到密码框等安全输入，请先点击其他窗口再开启"
    }
  }
}

/// 清理模式覆盖层窗口
class CleaningModeOverlayWindow: NSWindow {

  private let model = CleaningModeHUDModel()
  private let holdDuration: TimeInterval
  private var holdStartDate: Date?
  private var progressTimer: Timer?
  private var dismissWorkItem: DispatchWorkItem?
  var onDismissed: (() -> Void)?

  // MARK: - Initialization

  init(holdDuration: TimeInterval) {
    self.holdDuration = holdDuration
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 420, height: 128),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )

    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    // 与 HighlightOverlayWindow 同级：高于普通窗口，且可被 ScreenCaptureKit 捕获
    level = NSWindow.Level(rawValue: 35)
    ignoresMouseEvents = true   // 纯展示：擦拭时误点不响应、永不抢焦点
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    sharingType = .readOnly

    let hosting = NSHostingView(rootView: CleaningModeHUDView(model: model))
    hosting.frame = NSRect(origin: .zero, size: frame.size)
    hosting.autoresizingMask = [.width, .height]
    contentView = hosting
  }

  // MARK: - 展示状态（均由 CleaningModeController 在主线程调用）

  /// 进入锁定态并常驻显示
  func showLocked() {
    cancelScheduledDismiss()
    stopProgressTimer()
    holdStartDate = nil
    model.phase = .locked
    model.secureWarning = IsSecureEventInputEnabled()
    model.holdActive = false
    model.progress = 0
    positionAtTopCenter()
    orderFrontRegardless()
  }

  /// 按住手势开始：启动进度环刷新（Timer 仅在手势期间存活）
  func holdDidBegin(startDate: Date) {
    holdStartDate = startDate
    model.holdActive = true
    progressTimer?.invalidate()
    let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
      self?.tickProgress()
    }
    RunLoop.main.add(timer, forMode: .common)
    progressTimer = timer
  }

  /// 按住手势结束（未达时长）：进度环复位
  func holdDidEnd() {
    stopProgressTimer()
    model.holdActive = false
    model.progress = 0
  }

  /// 安全输入占用警告开关
  func setSecureWarning(visible: Bool) {
    model.secureWarning = visible
  }

  /// 手势解锁成功：展示「已解锁」后自动淡出
  func showUnlocked() {
    stopProgressTimer()
    holdStartDate = nil
    model.phase = .unlocked
    model.holdActive = false
    model.secureWarning = false
    model.progress = 1
    positionAtTopCenter()
    orderFrontRegardless()
    scheduleDismiss(after: 1.2)
  }

  /// 安全输入占用导致拒绝开启：短暂提示后消失
  func showRefused() {
    cancelScheduledDismiss()
    stopProgressTimer()
    holdStartDate = nil
    model.phase = .refused
    model.holdActive = false
    model.progress = 0
    positionAtTopCenter()
    orderFrontRegardless()
    scheduleDismiss(after: 2.6)
  }

  // MARK: - Private

  private func tickProgress() {
    guard let start = holdStartDate else {
      stopProgressTimer()
      return
    }
    let elapsed = Date().timeIntervalSince(start)
    model.progress = min(1.0, elapsed / holdDuration)
  }

  private func stopProgressTimer() {
    progressTimer?.invalidate()
    progressTimer = nil
  }

  deinit {
    progressTimer?.invalidate()
    dismissWorkItem?.cancel()
  }

  private func scheduleDismiss(after seconds: TimeInterval) {
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.orderOut(nil)
      self.onDismissed?()
    }
    dismissWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
  }

  private func cancelScheduledDismiss() {
    dismissWorkItem?.cancel()
    dismissWorkItem = nil
  }

  /// 置于鼠标所在屏幕的中上方（擦拭时视线焦点区域）
  private func positionAtTopCenter() {
    let mouseLocation = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main
    guard let visibleFrame = screen?.visibleFrame else { return }
    let size = frame.size
    let x = visibleFrame.midX - size.width / 2
    let y = visibleFrame.maxY - visibleFrame.height * 0.22 - size.height
    setFrameOrigin(NSPoint(x: x, y: y))
  }
}

// MARK: - HUD View

/// 清理模式 HUD 视图
struct CleaningModeHUDView: View {

  @ObservedObject var model: CleaningModeHUDModel

  /// 与 GlassToggle 一致的品牌绿
  private static let swiftUIAccentGreen = ToolboxGlassTheme.swiftUISwitchGreen

  var body: some View {
    HStack(spacing: 18) {
      progressRing
        .frame(width: 60, height: 60)

      VStack(alignment: .leading, spacing: 5) {
        Text(model.title)
          .font(.system(size: 14, weight: .semibold))
          .foregroundColor(ToolboxGlassTheme.swiftUILabelPrimary)

        Text(model.subtitle)
          .font(.system(size: 11))
          .foregroundColor(subtitleColor)
      }

      Spacer(minLength: 0)
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 20)
    .toolboxGlassBackground(cornerRadius: 22, style: .regular)
    .overlay {
      if shouldShowAccentBorder {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
          .strokeBorder(borderColor, lineWidth: 0.9)
      }
    }
    .animation(.easeInOut(duration: 0.18), value: model.phase)
    .animation(.easeInOut(duration: 0.18), value: model.secureWarning)
  }

  /// macOS 14/15 回退层自带常规边框；仅在警告/解锁/拒绝状态或 macOS 26+ 时叠加外框
  private var shouldShowAccentBorder: Bool {
    if #available(macOS 26.0, *) { return true }
    return model.phase != .locked || model.secureWarning
  }

  private var subtitleColor: Color {
    switch model.phase {
    case .locked:
      return model.secureWarning ? ToolboxGlassTheme.swiftUIWarningOrange : ToolboxGlassTheme.swiftUILabelSecondary
    case .unlocked:
      return Self.swiftUIAccentGreen
    case .refused:
      return ToolboxGlassTheme.swiftUIWarningOrange
    }
  }

  private var borderColor: Color {
    switch model.phase {
    case .locked: return model.secureWarning ? ToolboxGlassTheme.swiftUIWarningOrange.opacity(0.45) : ToolboxGlassTheme.swiftUIPanelBorder
    case .unlocked: return Self.swiftUIAccentGreen.opacity(0.55)
    case .refused: return ToolboxGlassTheme.swiftUIWarningOrange.opacity(0.5)
    }
  }

  /// ⌘L 三秒进度环
  private var progressRing: some View {
    ZStack {
      Circle()
        .stroke(ToolboxGlassTheme.swiftUISubtleDivider, lineWidth: 5)

      Circle()
        .trim(from: 0, to: CGFloat(max(model.progress, model.phase == .unlocked ? 1 : 0)))
        .stroke(ringColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
        .rotationEffect(.degrees(-90))
        .animation(.linear(duration: 0.033), value: model.progress)

      Text("⌘L")
        .font(.system(size: 12, weight: .medium, design: .monospaced))
        .foregroundColor(model.holdActive || model.phase == .unlocked ? ToolboxGlassTheme.swiftUILabelPrimary : ToolboxGlassTheme.swiftUILabelMuted)
    }
  }

  private var ringColor: Color {
    model.phase == .refused
      ? ToolboxGlassTheme.swiftUIWarningOrange
      : Self.swiftUIAccentGreen
  }
}
