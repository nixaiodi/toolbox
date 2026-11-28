// Copyright 2026 Toolbox. All rights reserved.
//
// MCOverlayWindowPolicyTests.swift
// 保护 CGWindowListCreateDescriptionFromArray 裸 CGWindowID CFArray 桥接与
// MC 宿主覆盖窗判别逻辑，防止传入 [NSNumber] 导致返回空数组的静默回归。

import CoreGraphics
import Foundation

@main
struct MCOverlayWindowPolicyTests {
  static func main() {
    // 1. CFArray 必须存储裸 CGWindowID 整数值而非 NSNumber 对象指针
    let sampleIDs: [UInt32] = [0, 101, 202, 303]
    guard let cfArr = MCOverlayWindowPolicy.makeCGWindowIDCFArray(sampleIDs) else {
      preconditionFailure("有效窗口 ID 列表必须成功生成 CFArray")
    }
    precondition(CFArrayGetCount(cfArr) == 3, "0 号无效窗口应被过滤")
    let raw0 = UInt(bitPattern: CFArrayGetValueAtIndex(cfArr, 0))
    let raw1 = UInt(bitPattern: CFArrayGetValueAtIndex(cfArr, 1))
    let raw2 = UInt(bitPattern: CFArrayGetValueAtIndex(cfArr, 2))
    precondition(raw0 == 101 && raw1 == 202 && raw2 == 303, "CFArray 元素必须是裸 CGWindowID 值")
    precondition(MCOverlayWindowPolicy.makeCGWindowIDCFArray([0]) == nil, "全 0 列表应返回 nil")

    // 2. 实测 CoreGraphics 描述查询：从系统在屏窗口取一个真实 wid，必须查回非空描述
    if let liveList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
       let firstWid = liveList.compactMap({ $0[kCGWindowNumber as String] as? Int }).first(where: { $0 > 0 }) {
      let wid = UInt32(firstWid)
      guard let desc = MCOverlayWindowPolicy.windowDescriptions(for: [wid]) else {
        preconditionFailure("真实在屏窗口查询描述不得返回 nil")
      }
      precondition(!desc.isEmpty, "CGWindowListCreateDescriptionFromArray 必须返回真实窗口描述（若为空说明 CFArray 传参类型退化）")
      let returnedWid = desc.first?[kCGWindowNumber as String] as? Int
      precondition(returnedWid == firstWid, "返回描述的 wid 必须与请求一致")
    }

    // 3. 宿主覆盖窗判别边界用例
    let hosts: Set<pid_t> = [1093, 1355]

    let activeOverlay: [String: Any] = [
      kCGWindowOwnerPID as String: pid_t(1093),
      kCGWindowLayer as String: 16,
      kCGWindowIsOnscreen as String: true,
    ]
    precondition(
      MCOverlayWindowPolicy.containsActiveHostMCOverlay(in: [activeOverlay], hostPids: hosts),
      "在屏宿主 layer 16 覆盖窗必须判为 true"
    )

    let offscreenHostLayer16: [String: Any] = [
      kCGWindowOwnerPID as String: pid_t(1093),
      kCGWindowLayer as String: 16,
    ]
    precondition(
      !MCOverlayWindowPolicy.containsActiveHostMCOverlay(in: [offscreenHostLayer16], hostPids: hosts),
      "离屏宿主 layer 16 窗口不得误判为激活"
    )

    let wallpaperWindow: [String: Any] = [
      kCGWindowOwnerPID as String: pid_t(1093),
      kCGWindowLayer as String: 16,
      kCGWindowIsOnscreen as String: true,
      kCGWindowName as String: "Wallpaper",
    ]
    precondition(
      !MCOverlayWindowPolicy.containsActiveHostMCOverlay(in: [wallpaperWindow], hostPids: hosts),
      "Wallpaper 窗口不得误判为 MC 覆盖窗"
    )

    let thirdPartyFloatingWindow: [String: Any] = [
      kCGWindowOwnerPID as String: pid_t(9999),
      kCGWindowLayer as String: 3,
      kCGWindowIsOnscreen as String: true,
    ]
    precondition(
      !MCOverlayWindowPolicy.containsActiveHostMCOverlay(in: [thirdPartyFloatingWindow], hostPids: hosts),
      "非宿主普通悬浮窗不得误判为 MC 覆盖窗"
    )

    let hostLayer20Window: [String: Any] = [
      kCGWindowOwnerPID as String: pid_t(1355),
      kCGWindowLayer as String: 20,
      kCGWindowIsOnscreen as String: true,
    ]
    precondition(
      !MCOverlayWindowPolicy.containsActiveHostMCOverlay(in: [hostLayer20Window], hostPids: hosts),
      "layer 2–19 之外的宿主窗口不得判为 MC 覆盖窗"
    )

    print("MC_OVERLAY_WINDOW_POLICY_OK")
  }
}
