// Copyright 2026 Toolbox. All rights reserved.
//
// MCExitEffectPolicyTests.swift
// 保护调度中心关窗 Metal 特效的纯逻辑契约：
// 1. MCExitUniforms 严格 96 字节对齐（匹配 Effects/prelude.metal）
// 2. 特效元数据头部解析与边界钳制
// 3. 画布外扩屏幕裁剪与 Top-Left 像素 Uniform 坐标映射
// 4. 特效随机/指定选择与倍速时长计算

import CoreGraphics
import Foundation
import simd

@main
struct MCExitEffectPolicyTests {
  static func main() {
    // 1. Uniforms 布局必须严格 96 字节
    precondition(MemoryLayout<MCExitUniforms>.stride == 96, "MCExitUniforms stride 必须为 96 字节")

    // 2. 元数据解析（中文名、边界钳制、padding screen、事件列表）
    let sampleSource = """
    // @name Shatter
    // @name.zh 玻璃碎裂
    // @description Cracks like glass.
    // @description.zh 像玻璃一样碎裂。
    // @duration 1.05
    // @padding 240
    // @events close, quit
    float4 effect(float2 p, constant Exit& u, texture2d<float> tex) { return float4(0); }
    """
    let meta = MCExitEffectMeta.parse(source: sampleSource, fallbackName: "shatter")
    precondition(meta.displayName == "玻璃碎裂")
    precondition(meta.displayDescription == "像玻璃一样碎裂。")
    precondition(abs(meta.duration - 1.05) < 0.001)
    precondition(meta.padding == 240)
    precondition(meta.events == [.close, .quit])

    let extremeSource = """
    // @duration 99.0
    // @padding screen
    """
    let extremeMeta = MCExitEffectMeta.parse(source: extremeSource, fallbackName: "full")
    precondition(extremeMeta.duration == 6.0, "duration 上限应钳制在 6.0")
    precondition(extremeMeta.padding == nil, "@padding screen 应解析为 nil")
    precondition(extremeMeta.displayName == "full")

    // 3. 画布外扩与屏幕边界裁剪
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let winAK = CGRect(x: 100, y: 500, width: 300, height: 200)
    let canvas = MCExitEffectPolicy.canvasFrame(windowAppKitFrame: winAK, screenFrame: screen, padding: 150)
    precondition(canvas == CGRect(x: 0, y: 350, width: 550, height: 500), "左侧超界部分应被裁剪到屏幕内")

    let fullCanvas = MCExitEffectPolicy.canvasFrame(windowAppKitFrame: winAK, screenFrame: screen, padding: nil)
    precondition(fullCanvas == screen, "padding=nil 时画布应等于整块屏幕")

    // 4. Uniform 像素坐标映射（2x Retina）
    let u = MCExitEffectPolicy.makeUniforms(
      windowAppKitFrame: winAK,
      canvasAppKitFrame: CGRect(x: 0, y: 350, width: 550, height: 500),
      cursorAppKitPoint: CGPoint(x: 120, y: 680),
      scale: 2.0,
      duration: 0.75,
      event: .close,
      hasSnapshot: true,
      cornerRadius: 12,
      accentRGBA: SIMD4(1, 0, 0, 1),
      seed: 0.5,
      shadow: false
    )
    precondition(u.size == SIMD2<Float>(1100, 1000))
    // winAK.minX=100 -> (100-0)*2=200; canvas.maxY=850, winAK.maxY=700 -> (850-700)*2=300
    precondition(u.win == SIMD4<Float>(200, 300, 600, 400))
    // cursorAK.x=120 -> 240; (850-680)*2 = 340
    precondition(u.cursor == SIMD2<Float>(240, 340))
    precondition(u.scale == 2.0 && u.hasSnapshot == 1 && u.shadow == 0)

    // 5. 特效选择（指定优先、随机避开上次）
    let ready = ["shatter", "burn", "oldtv"]
    precondition(
      MCExitEffectPolicy.selectEffectID(preferredID: "burn", readyIDs: ready, lastPlayedID: "burn") == "burn",
      "指定特效就绪时应优先使用指定特效"
    )
    let picked = MCExitEffectPolicy.selectEffectID(
      preferredID: MCExitEffectPolicy.randomEffectID,
      readyIDs: ["shatter", "burn"],
      lastPlayedID: "shatter",
      randomIndex: { _ in 0 }
    )
    precondition(picked == "burn", "随机池有多个特效时应避开上一次播放的特效")

    // 6. 有效时长计算
    precondition(abs(MCExitEffectPolicy.effectiveDuration(baseDuration: 1.0, speed: 1.4) - (1.0 / 1.4)) < 0.001)
    precondition(MCExitEffectPolicy.effectiveDuration(baseDuration: 0.15, speed: 5.0) == 0.1)

    print("MC_EXIT_EFFECT_POLICY_OK")
  }
}
