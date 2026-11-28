// Copyright 2026 Toolbox. All rights reserved.
// Derived in part from Exit (https://github.com/kadaliao/exit), MIT License.
//
// MCExitEffectPolicy.swift
// 调度中心关窗 Metal 特效纯逻辑策略（Uniform 布局、元数据解析、画布几何与选择策略）。
// 零 AppKit/Metal 重框架依赖，供 build.sh 门禁独立编译校验。

import CoreGraphics
import Foundation
import simd

/// 触发事件类型，数值必须与 Effects/prelude.metal 中的 EVENT_* 宏严格一致。
enum MCExitEventKind: Int32, CaseIterable {
  case close = 0
  case open = 1
  case minimize = 2
  case quit = 3
}

/// 对应 Effects/prelude.metal 中的 `struct Exit`（含末尾填充严格 96 字节）。
struct MCExitUniforms {
  var win: SIMD4<Float> = .zero
  var accent: SIMD4<Float> = SIMD4(0.35, 0.55, 1.0, 1)
  var size: SIMD2<Float> = .zero
  var cursor: SIMD2<Float> = .zero
  var progress: Float = 0
  var time: Float = 0
  var duration: Float = 1
  var seed: Float = 0
  var scale: Float = 2
  var event: Int32 = 0
  var hasSnapshot: Int32 = 1
  var corner: Float = 20
  var shadow: Float = 0
  private var pad0: Float = 0
  private var pad1: Float = 0
  private var pad2: Float = 0

  init() {}
}

/// 从 `.metal` 头部 `// @key value` 注释解析的特效元数据。
struct MCExitEffectMeta: Equatable {
  var name: String
  var nameZh: String?
  var description: String?
  var descriptionZh: String?
  var duration: Double = 0.7
  /// 窗口四周外扩绘制画布（点）。`nil` 表示铺满所在屏幕。
  var padding: CGFloat? = 160
  var events: Set<MCExitEventKind> = [.close, .quit, .minimize]

  var displayName: String {
    if let zh = nameZh, !zh.isEmpty { return zh }
    return name
  }

  var displayDescription: String? {
    if let zh = descriptionZh, !zh.isEmpty { return zh }
    return description
  }

  static func parse(source: String, fallbackName: String) -> MCExitEffectMeta {
    var meta = MCExitEffectMeta(name: fallbackName)
    for raw in source.split(separator: "\n", omittingEmptySubsequences: false).prefix(60) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard line.hasPrefix("//") else {
        if line.isEmpty { continue } else { break }
      }
      let body = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
      guard body.hasPrefix("@") else { continue }
      let parts = body.dropFirst().split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
      guard let key = parts.first.map(String.init) else { continue }
      let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
      switch key.lowercased() {
      case "name":
        if !value.isEmpty { meta.name = value }
      case "name.zh":
        if !value.isEmpty { meta.nameZh = value }
      case "description":
        if !value.isEmpty { meta.description = value }
      case "description.zh":
        if !value.isEmpty { meta.descriptionZh = value }
      case "duration":
        if let v = Double(value) {
          meta.duration = min(max(v, 0.15), 6.0)
        }
      case "padding":
        if value.lowercased() == "screen" {
          meta.padding = nil
        } else if let v = Double(value) {
          meta.padding = CGFloat(min(max(v, 0), 2000))
        }
      case "events":
        let parsed = value
          .split(whereSeparator: { $0 == "," || $0 == " " })
          .compactMap { token -> MCExitEventKind? in
            switch token.lowercased() {
            case "close": return .close
            case "open": return .open
            case "minimize": return .minimize
            case "quit": return .quit
            default: return nil
            }
          }
        if !parsed.isEmpty { meta.events = Set(parsed) }
      default:
        break
      }
    }
    return meta
  }
}

/// 调度中心特效画布几何与选择策略（纯函数，无副作用）。
enum MCExitEffectPolicy {

  static let randomEffectID = "random"
  static let defaultSpeed: Double = 1.4
  static let minWindowSide: CGFloat = 24

  /// 速度档位选项（UI 展示与持久化共用）。
  static let speedPresets: [(label: String, value: Double)] = [
    ("优雅 1.0x", 1.0),
    ("轻快 1.4x", 1.4),
    ("极速 1.8x", 1.8),
  ]

  /// 计算 AppKit 坐标系下的 Metal 绘制画布矩形（限制在所在屏幕范围内并取整）。
  static func canvasFrame(
    windowAppKitFrame: CGRect,
    screenFrame: CGRect,
    padding: CGFloat?
  ) -> CGRect? {
    let raw: CGRect
    if let pad = padding {
      raw = windowAppKitFrame.insetBy(dx: -pad, dy: -pad).intersection(screenFrame)
    } else {
      raw = screenFrame
    }
    let integral = raw.integral
    guard !integral.isNull, integral.width >= 1, integral.height >= 1 else {
      return nil
    }
    return integral
  }

  /// 构造初始帧 Uniform（AppKit 点坐标 → 画布局部 Top-Left 像素坐标）。
  static func makeUniforms(
    windowAppKitFrame winAK: CGRect,
    canvasAppKitFrame canvasAK: CGRect,
    cursorAppKitPoint cursorAK: CGPoint,
    scale: CGFloat,
    duration: Double,
    event: MCExitEventKind,
    hasSnapshot: Bool,
    cornerRadius: CGFloat,
    accentRGBA: SIMD4<Float>,
    seed: Float,
    shadow: Bool
  ) -> MCExitUniforms {
    var u = MCExitUniforms()
    let s = Float(max(scale, 1))
    u.size = SIMD2(Float(canvasAK.width) * s, Float(canvasAK.height) * s)
    u.win = SIMD4(
      Float(winAK.minX - canvasAK.minX) * s,
      Float(canvasAK.maxY - winAK.maxY) * s,
      Float(winAK.width) * s,
      Float(winAK.height) * s
    )
    u.cursor = SIMD2(
      Float(cursorAK.x - canvasAK.minX) * s,
      Float(canvasAK.maxY - cursorAK.y) * s
    )
    u.duration = Float(max(duration, 0.1))
    u.seed = seed
    u.scale = s
    u.event = event.rawValue
    u.hasSnapshot = hasSnapshot ? 1 : 0
    u.corner = Float(max(cornerRadius, 0)) * s
    u.shadow = (shadow && event != .open) ? 1 : 0
    u.accent = accentRGBA
    return u
  }

  /// 计算实际播放时长（带最小时长兜底）。
  static func effectiveDuration(baseDuration: Double, speed: Double) -> Double {
    let safeSpeed = min(max(speed, 0.2), 5.0)
    return max(0.1, baseDuration / safeSpeed)
  }

  /// 选择本次播放的特效 ID。
  /// - 指定 ID 就绪时直接返回；否则（含 `random`）从就绪列表里尽量避开上次特效随机选取。
  static func selectEffectID(
    preferredID: String,
    readyIDs: [String],
    lastPlayedID: String?,
    randomIndex: (Int) -> Int = { Int.random(in: 0..<$0) }
  ) -> String? {
    guard !readyIDs.isEmpty else { return nil }
    if preferredID != randomEffectID, readyIDs.contains(preferredID) {
      return preferredID
    }
    var pool = readyIDs
    if pool.count > 1, let lastPlayedID {
      pool.removeAll { $0 == lastPlayedID }
    }
    let idx = max(0, min(randomIndex(pool.count), pool.count - 1))
    return pool[idx]
  }
}
