import AppKit

/// 排列功能三个高亮条的覆层视图
class SnapLayoutsOverlayView: NSView {

  /// 悬停变化回调（用于外部同步 snap 延迟）
  var onHoverChange: ((Int?) -> Void)?

  var hoveredOption: Int? = nil {
    didSet {
      if oldValue != hoveredOption {
        ensureAnimTimer()  // 确保延伸动画有 timer 驱动
        needsDisplay = true
        window?.display()
        onHoverChange?(hoveredOption)
      }
    }
  }

  // MARK: - 尺寸配置

  private let segmentWidth: CGFloat = 80      // 默认宽度（缩小）
  private let segmentGap: CGFloat = 28
  private let segmentHeight: CGFloat = 6
  private let cornerRadius: CGFloat = 3
  private let extendTarget: CGFloat = 1.6     // 悬停时宽度倍率（80→128）
  private let shrinkTarget: CGFloat = 0.75    // 非活动条宽度倍率（80→60）
  private let hoverAnimDuration: CFTimeInterval = 0.6  // 悬停延伸动画时长

  // MARK: - 动画状态

  private var animStartTime: CFTimeInterval = 0
  private var animTimer: Timer?

  private struct BarAnimState {
    var opacity: CGFloat = 1        // 出现动画
    var appearScale: CGFloat = 1    // 出现缩放
    var extendProgress: CGFloat = 0  // 悬停延伸进度 0~1
  }
  private var barAnimStates = [BarAnimState(), BarAnimState(), BarAnimState()]

  // MARK: - Init / Deinit

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  deinit {
    stopAnimTimer()
  }

  // MARK: - 出现动画

  func playAppearAnimation() {
    ensureAnimTimer()
    animStartTime = CACurrentMediaTime()
    for i in 0..<3 {
      barAnimStates[i] = BarAnimState(opacity: 0, appearScale: 0.6, extendProgress: 0)
    }
    needsDisplay = true
  }

  // MARK: - Timer

  private func ensureAnimTimer() {
    guard animTimer == nil else { return }
    let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
      self?.updateAnimation()
    }
    RunLoop.main.add(timer, forMode: .common)
    animTimer = timer
  }

  private func stopAnimTimer() {
    animTimer?.invalidate()
    animTimer = nil
  }

  private func updateAnimation() {
    let now = CACurrentMediaTime()
    var allDone = true

    for i in 0..<3 {
      var state = barAnimStates[i]

      // 出现动画（前 0.3s）
      let stagger: CFTimeInterval = (i == 1) ? 0.0 : 0.05
      let appearElapsed = now - animStartTime - stagger
      if appearElapsed >= 0 {
        let t = min(CGFloat(appearElapsed / 0.25), 1.0)
        let eased = easeOutCubic(t)
        state.opacity = eased
        state.appearScale = 0.6 + 0.4 * eased
        if t < 1.0 { allDone = false }
      } else {
        state.opacity = 0
        state.appearScale = 0.6
        allDone = false
      }

      // 悬停延伸动画
      let isActive = (hoveredOption == i)
      let target: CGFloat = isActive ? 1.0 : 0.0
      let speed = CGFloat(1.0 / hoverAnimDuration / 60.0)  // 每帧进度增量

      if state.extendProgress < target {
        state.extendProgress = min(state.extendProgress + speed, target)
        allDone = false
      } else if state.extendProgress > target {
        state.extendProgress = max(state.extendProgress - speed, target)
        allDone = false
      }

      barAnimStates[i] = state
    }

    // 只有动画仍在进行时才标记需要重绘；完成后立即停掉 timer，避免空闲耗电
    if !allDone {
      needsDisplay = true
    }

    if allDone {
      stopAnimTimer()
    }
  }

  /// 隐藏或重置覆层时调用：清空 hover 状态并停止动画 timer，防止 overlay 不可见后仍持续重绘耗电
  func resetForHide() {
    hoveredOption = nil
    stopAnimTimer()
    needsDisplay = false
  }

  private func easeOutCubic(_ t: CGFloat) -> CGFloat {
    return 1.0 - pow(1.0 - t, 3)
  }

  /// 悬停延伸动画时长（外部用于 snap 延迟）
  var hoverDuration: CFTimeInterval { hoverAnimDuration }

  /// 当前最大的延伸进度（活动条的进度）
  private func maxExtendProgress() -> CGFloat {
    return barAnimStates.map(\.extendProgress).max() ?? 0
  }

  // MARK: - Draw

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    let totalContentWidth = 3 * segmentWidth + 2 * segmentGap
    let startX = (bounds.width - totalContentWidth) / 2
    let y = (bounds.height - segmentHeight) / 2

    for i in 0..<3 {
      let isActive = (hoveredOption == i)
      let anim = barAnimStates[i]

      // 宽度计算
      let widthScale: CGFloat
      if hoveredOption != nil {
        if isActive {
          widthScale = 1.0 + (extendTarget - 1.0) * anim.extendProgress
        } else {
          widthScale = 1.0 - (1.0 - shrinkTarget) * maxExtendProgress()
        }
      } else {
        widthScale = shrinkTarget + (1.0 - shrinkTarget) * (1.0 - anim.extendProgress)
      }

      let barW = max(round(segmentWidth * widthScale * anim.appearScale), 2)
      let barH = max(round(segmentHeight * anim.appearScale), 1)

      // 默认中心位置
      let defaultCenterX = startX + CGFloat(i) * (segmentWidth + segmentGap) + segmentWidth / 2

      // 等距偏移：活动条延伸 E 像素时，其他条偏移 E/2 保持间距相等
      let activeExtend = maxExtendProgress()
      let extendPixels = segmentWidth * (extendTarget - 1.0) * activeExtend * anim.appearScale
      let shift: CGFloat
      if let hovered = hoveredOption {
        if i == hovered {
          shift = 0
        } else if i < hovered {
          shift = -extendPixels / 2
        } else {
          shift = extendPixels / 2
        }
      } else {
        shift = 0
      }

      let finalCenterX = round(defaultCenterX + shift)
      let rectX = round(finalCenterX - barW / 2)
      let rectY = round(y + (segmentHeight - barH) / 2)

      let rect = NSRect(x: rectX, y: rectY, width: barW, height: barH)

      // 颜色
      let color: CGColor
      if isActive {
        color = CGColor(red: 0.35, green: 0.62, blue: 1.0, alpha: 1.0 * Double(anim.opacity))
      } else if hoveredOption != nil {
        color = CGColor(red: 1, green: 1, blue: 1, alpha: 0.18 * Double(anim.opacity))
      } else {
        color = CGColor(red: 1, green: 1, blue: 1, alpha: 0.3 * Double(anim.opacity))
      }

      // 绘制
      if isActive {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 8,
                      color: CGColor(red: 0.3, green: 0.55, blue: 1.0, alpha: 0.7 * Double(anim.opacity)))
        let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
      } else {
        let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()
      }
    }
  }

  // MARK: - Hit Test

  func optionAtPoint(_ point: NSPoint) -> Int? {
    let totalContentWidth = 3 * segmentWidth + 2 * segmentGap
    let startX = (bounds.width - totalContentWidth) / 2
    let y = (bounds.height - segmentHeight) / 2

    for index in 0..<3 {
      let x = startX + CGFloat(index) * (segmentWidth + segmentGap)
      let rect = NSRect(x: x - 10, y: y - 10, width: segmentWidth + 20, height: segmentHeight + 20)
      if rect.contains(point) {
        return index
      }
    }
    return nil
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
