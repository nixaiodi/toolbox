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

  /// 几何唯一来源（绘制与命中检测共用，见 SnapLayoutGeometry）
  private let metrics = SnapLayoutGeometry.Metrics.standard
  private let cornerRadius: CGFloat = 3
  /// 悬停放大动画时长（视觉反馈，要快）
  private let extendAnimDuration: CFTimeInterval = 0.22
  /// F-11-补：填充动画独立时长。必须比延伸（0.22s）慢半拍——条先到位、蓝色
  /// 继续向锚点方向跑，方向感才读得出来（0.22s 内扫完 128pt 读不出方向）。
  /// 与 0.22s 延伸、0.6s 确认三者各自独立（坑#6：不同用途不共用常量）。
  private let fillAnimDuration: CFTimeInterval = 0.38
  /// 悬停"确认"时长（决定是否真的排列，交互基线 INTERACTIONS §4 = 0.6s）
  private let snapValidationDuration: CFTimeInterval = 0.6

  // MARK: - 动画状态

  private var animStartTime: CFTimeInterval = 0
  private var animTimer: Timer?

  private struct BarAnimState {
    var opacity: CGFloat = 1        // 出现动画
    var appearScale: CGFloat = 1    // 出现缩放
    var extendProgress: CGFloat = 0  // 悬停延伸进度 0~1（线性时间进度，缓动在几何里施加）
    var fillProgress: CGFloat = 0    // F-11-补：方向性填充进度 0~1（独立时长，缓动在绘制时施加）
  }
  private var barAnimStates = [BarAnimState(), BarAnimState(), BarAnimState()]

  /// 当前动画状态 → 共享几何输入
  private func geometryStates() -> [SnapLayoutGeometry.BarState] {
    barAnimStates.map { SnapLayoutGeometry.BarState(appearScale: $0.appearScale, extendProgress: $0.extendProgress) }
  }

  /// 当前三条线条的实际矩形（绘制与命中检测都用它）
  private func currentFrames() -> [CGRect] {
    SnapLayoutGeometry.frames(
      containerWidth: bounds.width,
      containerHeight: bounds.height,
      states: geometryStates(),
      hovered: hoveredOption,
      metrics: metrics
    )
  }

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
        let eased = SnapLayoutGeometry.easeOutCubic(t)
        state.opacity = eased
        state.appearScale = 0.6 + 0.4 * eased
        if t < 1.0 { allDone = false }
      } else {
        state.opacity = 0
        state.appearScale = 0.6
        allDone = false
      }

      // 悬停延伸动画（视觉反馈用快曲线；"是否真的排列"的确认时长另算）
      let isActive = (hoveredOption == i)
      let target: CGFloat = isActive ? 1.0 : 0.0
      let speed = CGFloat(1.0 / extendAnimDuration / 60.0)  // 每帧进度增量

      if state.extendProgress < target {
        state.extendProgress = min(state.extendProgress + speed, target)
        allDone = false
      } else if state.extendProgress > target {
        state.extendProgress = max(state.extendProgress - speed, target)
        allDone = false
      }

      // F-11-补：方向性填充——独立时长（0.38s），比延伸慢半拍让方向可读；
      // 移出悬停时反向退回锚点（target=0）
      let fillTarget: CGFloat = isActive ? 1.0 : 0.0
      let fillSpeed = CGFloat(1.0 / fillAnimDuration / 60.0)
      if state.fillProgress < fillTarget {
        state.fillProgress = min(state.fillProgress + fillSpeed, fillTarget)
        allDone = false
      } else if state.fillProgress > fillTarget {
        state.fillProgress = max(state.fillProgress - fillSpeed, fillTarget)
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

  /// 悬停"确认"时长：外部（WindowArrangementManager）用它决定松手后需要保持多久
  /// 才算真的排列。它与放大动画时长**解耦**：动画是反馈（0.22s 够快），
  /// 确认是交互基线（INTERACTIONS §4 = 0.6s，保持不变）。
  var hoverDuration: CFTimeInterval { snapValidationDuration }

  // MARK: - Draw

  override func draw(_ dirtyRect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }

    // 几何来自共享实现：绘制与命中检测不会再各写一套公式（2026-09-10 问题1-C）
    let frames = currentFrames()

    for (i, frame) in frames.enumerated() {
      let isActive = (hoveredOption == i)
      let anim = barAnimStates[i]
      let rect = frame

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
      let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
      if isActive {
        // F-11 方向性填充：轨道层（整条 footprint）+ 填充层（按锚点方向生长，辉光随填充）。
        // 几何（放大/退让/命中）不变，只改涂色；填充进度与条宽用同一条 ease-out 曲线。
        // 轨道层：给"蓝色还没填到"的区域一个 footprint 预期
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18 * Double(anim.opacity)))
        ctx.addPath(path)
        ctx.fillPath()

        // 填充层：clip 到圆角路径内，从锚点方向长出来（独立 0.38s 节奏）
        let eased = SnapLayoutGeometry.easeOutCubic(anim.fillProgress)
        let anchor = SnapLayoutGeometry.fillAnchor(forBarIndex: i)
        let fillRect = SnapLayoutGeometry.fillRect(in: rect, anchor: anchor, progress: eased)
        if fillRect.width >= 1 {
          ctx.saveGState()
          ctx.addPath(path)
          ctx.clip()
          // 立体感由这里绘制的蓝色辉光提供（窗口自身阴影已关闭，见 ArrangementOverlayWindow）
          ctx.setShadow(offset: .zero, blur: 8,
                        color: CGColor(red: 0.3, green: 0.55, blue: 1.0, alpha: 0.7 * Double(anim.opacity)))
          ctx.setFillColor(CGColor(red: 0.35, green: 0.62, blue: 1.0, alpha: 1.0 * Double(anim.opacity)))
          ctx.fill(fillRect)
          // F-11-补：填充前沿 2pt 白色亮头——移动中的"光标头"，方向一目了然；填满即消失
          if anim.fillProgress < 1 {
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9 * Double(anim.opacity)))
            let tipW: CGFloat = 2
            switch anchor {
            case .leading:
              ctx.fill(CGRect(x: fillRect.maxX - tipW, y: fillRect.minY, width: tipW, height: fillRect.height))
            case .trailing:
              ctx.fill(CGRect(x: fillRect.minX, y: fillRect.minY, width: tipW, height: fillRect.height))
            case .center:
              ctx.fill(CGRect(x: fillRect.minX, y: fillRect.minY, width: tipW, height: fillRect.height))
              ctx.fill(CGRect(x: fillRect.maxX - tipW, y: fillRect.minY, width: tipW, height: fillRect.height))
            }
          }
          ctx.restoreGState()
        }

        // F-11-补2：目的地端点亮标——左条最左、中条两端、右条最右。
        // 悬停全程常驻（与填充进度无关），标示"操作的是哪条 + 蓝色流向哪条边"。
        // 直径 = 条高（6pt），恰与圆角端帽（radius 3）内切，视觉是"发亮的端帽"。
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let dotRadius = rect.height / 2
        func drawEndpointDot(atEnd centerX: CGFloat) {
          ctx.setShadow(offset: .zero, blur: 3,
                        color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.6 * Double(anim.opacity)))
          ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95 * Double(anim.opacity)))
          ctx.fillEllipse(in: CGRect(x: centerX - dotRadius, y: rect.midY - dotRadius,
                                     width: dotRadius * 2, height: dotRadius * 2))
        }
        switch i {
        case 0:
          drawEndpointDot(atEnd: rect.minX + dotRadius)   // 左条：最左端
        case 1:
          drawEndpointDot(atEnd: rect.minX + dotRadius)   // 中条：两端
          drawEndpointDot(atEnd: rect.maxX - dotRadius)
        default:
          drawEndpointDot(atEnd: rect.maxX - dotRadius)   // 右条：最右端
        }
        ctx.restoreGState()
      } else {
        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()
      }
    }
  }

  // MARK: - Hit Test

  /// 命中检测使用**当前动画几何**：条放大后命中区跟着一起变，
  /// 不再出现"悬停放大条两端却跳到邻线 / 判成空白导致抖动"（问题1-C）。
  func optionAtPoint(_ point: NSPoint) -> Int? {
    SnapLayoutGeometry.hitIndex(
      point: point,
      frames: currentFrames(),
      currentHover: hoveredOption,
      metrics: metrics
    )
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
