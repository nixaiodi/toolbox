#!/usr/bin/env swift
// macOS 27 Mission Control AX 诊断脚本
// 用法: swift tools/diag_mc.swift

import AppKit
import ApplicationServices

func section(_ title: String) {
  print("\n===== \(title) =====")
}

section("1. 系统信息")
let osVersion = ProcessInfo.processInfo.operatingSystemVersion
print("macOS \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")

section("2. 辅助功能权限")
let trusted = AXIsProcessTrusted()
print("AXIsProcessTrusted (本诊断进程): \(trusted)")
// 注意：诊断脚本自身需要辅助功能权限才能读 Dock AX 树

section("3. Dock 进程")
guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
  print("❌ Dock 进程未找到")
  exit(1)
}
print("Dock PID: \(dockApp.processIdentifier)")
print("Dock 名称: \(dockApp.localizedName ?? "nil")")
print("Dock 路径: \(dockApp.bundleURL?.path ?? "nil")")

section("4. Dock AX 根元素")
let dockAX = AXUIElementCreateApplication(dockApp.processIdentifier)

func getString(_ el: AXUIElement, _ attr: String) -> String? {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
  return ref as? String
}
func getChildren(_ el: AXUIElement) -> [AXUIElement] {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else { return [] }
  return ref as? [AXUIElement] ?? []
}
func getAttrNames(_ el: AXUIElement) -> [String] {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, "AXAttributeNames" as CFString, &ref) == .success else { return [] }
  return ref as? [String] ?? []
}
func getActions(_ el: AXUIElement) -> [String] {
  var names: CFArray?
  AXUIElementCopyActionNames(el, &names)
  return (names as? [String]) ?? []
}
func getSize(_ el: AXUIElement) -> CGSize? {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &ref) == .success else { return nil }
  var size = CGSize.zero
  if let axVal = ref, AXValueGetValue(axVal as! AXValue, .cgSize, &size) { return size }
  return nil
}
func getPos(_ el: AXUIElement) -> CGPoint? {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &ref) == .success else { return nil }
  var pt = CGPoint.zero
  if let axVal = ref, AXValueGetValue(axVal as! AXValue, .cgPoint, &pt) { return pt }
  return nil
}

let role = getString(dockAX, kAXRoleAttribute) ?? "nil"
let title = getString(dockAX, kAXTitleAttribute) ?? "nil"
print("role=\(role) title=\(title)")
print("attributes: \(getAttrNames(dockAX).joined(separator: ", "))")
print("actions: \(getActions(dockAX).joined(separator: ", "))")

let topChildren = getChildren(dockAX)
print("top-level children count: \(topChildren.count)")
for (i, child) in topChildren.prefix(15).enumerated() {
  let r = getString(child, kAXRoleAttribute) ?? "?"
  let t = getString(child, kAXTitleAttribute) ?? ""
  let s = getSize(child).map { "(\(Int($0.width)),\(Int($0.height)))" } ?? "nil"
  print("  [\(i)] role=\(r) title='\(t)' size=\(s)")
}

section("5. Dock AX 树深度遍历（找大尺寸 Button）")
func dumpTree(_ el: AXUIElement, depth: Int, maxDepth: Int, screenArea: CGFloat, screenH: CGFloat) {
  guard depth <= maxDepth else { return }
  let role = getString(el, kAXRoleAttribute) ?? "?"
  let title = getString(el, kAXTitleAttribute) ?? ""
  let size = getSize(el)
  let pos = getPos(el)

  if let s = size, s.width > 20, s.height > 20 {
    let area = s.width * s.height
    let ratio = area / screenArea
    let posStr = pos.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "nil"
    let marker = (role == "AXButton" && s.width > 50 && s.height > 50 && ratio > 0.002 && ratio < 0.6) ? " ★THUMB?" : ""
    if depth <= 8 || marker.isEmpty == false {
      print(String(repeating: "  ", count: depth) + "[d\(depth)] \(role) '\(title)' size=(\(Int(s.width)),\(Int(s.height))) pos=\(posStr) ratio=\(String(format: "%.4f", ratio))\(marker)")
    }
  }

  for child in getChildren(el) {
    dumpTree(child, depth: depth + 1, maxDepth: maxDepth, screenArea: screenArea, screenH: screenH)
  }
}

if let screen = NSScreen.main {
  let frame = screen.frame
  let area = frame.width * frame.height
  print("主屏: \(Int(frame.width))x\(Int(frame.height)) area=\(Int(area))")
  dumpTree(dockAX, depth: 0, maxDepth: 12, screenArea: area, screenH: frame.height)
} else {
  print("无法获取主屏信息")
  dumpTree(dockAX, depth: 0, maxDepth: 12, screenArea: 1920*1080, screenH: 1080)
}

section("6. AXExpose 通知注册测试")
let notifications = [
  "AXExposeShowAllWindows",
  "AXExposeShowFrontWindows",
  "AXExposeShowDesktop",
  "AXExposeExit",
  // 备选名称（如果 macOS 27 改了名字）
  "AXExposeBegin",
  "AXExposeEnd",
  "AXWindowShown",
  "AXFocusedWindowChanged",
  "AXLayoutChanged",
]

func axCallback(observer: AXObserver, element: AXUIElement, notification: CFString, refcon: UnsafeMutableRawPointer?) {
  print("  🔔 收到通知: \(notification)")
}

var observer: AXObserver?
let status = AXObserverCreate(dockApp.processIdentifier, axCallback, &observer)
print("AXObserverCreate status: \(status.rawValue) (\(status == .success ? "成功" : "失败"))")

if let obs = observer {
  for name in notifications {
    let addStatus = AXObserverAddNotification(obs, dockAX, name as CFString, nil)
    let desc: String
    switch addStatus {
    case .success: desc = "成功"
    case .notificationUnsupported: desc = "不支持(notificationUnsupported)"
    case .notificationAlreadyRegistered: desc = "已注册"
    default: desc = "错误(\(addStatus.rawValue))"
    }
    print("  注册 '\(name)': \(desc)")
  }
  print("（请打开/关闭调度中心，观察是否收到通知…本脚本 10 秒后退出）")
  CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
  RunLoop.main.run(until: Date().addingTimeInterval(10))
} else {
  print("❌ 无法创建 AXObserver — 辅助功能权限可能不足")
}

section("诊断完成")
exit(0)
