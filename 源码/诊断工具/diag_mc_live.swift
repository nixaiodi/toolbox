#!/usr/bin/env swift
// macOS 27 Mission Control 实时诊断：监听 AXExpose 通知 + MC 打开时 dump AX 树
// 运行后请在 30 秒内打开调度中心（三指上滑或 F3），保持 3 秒再退出

import AppKit
import ApplicationServices

func log(_ msg: String) {
  let fmt = DateFormatter()
  fmt.dateFormat = "HH:mm:ss.SSS"
  print("[\(fmt.string(from: Date()))] \(msg)")
}

log("诊断启动 — 请在 30 秒内打开调度中心（保持约 3 秒再关闭）")

guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
  log("❌ Dock 未找到"); exit(1)
}
let dockPID = dockApp.processIdentifier
log("Dock PID=\(dockPID)")

let dockAX = AXUIElementCreateApplication(dockPID)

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
func getSize(_ el: AXUIElement) -> CGSize? {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &ref) == .success else { return nil }
  var s = CGSize.zero
  if let v = ref, CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cgSize, &s) { return s }
  return nil
}
func getPos(_ el: AXUIElement) -> CGPoint? {
  var ref: AnyObject?
  guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &ref) == .success else { return nil }
  var p = CGPoint.zero
  if let v = ref, CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cgPoint, &p) { return p }
  return nil
}

func dumpTree(_ el: AXUIElement, depth: Int, maxDepth: Int) {
  guard depth <= maxDepth else { return }
  let role = getString(el, kAXRoleAttribute) ?? "?"
  let title = getString(el, kAXTitleAttribute) ?? ""
  let size = getSize(el)
  let pos = getPos(el)
  let children = getChildren(el)

  if let s = size, s.width > 15, s.height > 15 {
    let posStr = pos.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "nil"
    let sub = children.isEmpty ? "" : " children=\(children.count)"
    print(String(repeating: "  ", count: depth) + "[d\(depth)] \(role) '\(title)' size=(\(Int(s.width)),\(Int(s.height))) pos=\(posStr)\(sub)")
  }

  for c in children {
    dumpTree(c, depth: depth + 1, maxDepth: maxDepth)
  }
}

func dumpAllScreens() {
  log("屏幕列表:")
  for (i, s) in NSScreen.screens.enumerated() {
    let f = s.frame
    print("  screen[\(i)] \(s.localizedName) frame=(\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width)),\(Int(f.height))) isMain=\(s == NSScreen.main)")
  }
}

dumpAllScreens()

func axCallback(observer: AXObserver, element: AXUIElement, notification: CFString, refcon: UnsafeMutableRawPointer?) {
  let name = notification as String
  log("🔔 通知: \(name)")
  DispatchQueue.main.async {
    if name == "AXExposeExit" {
      log("MC 退出 — dump 树（应几乎为空）")
      dumpTree(dockAX, depth: 0, maxDepth: 10)
    } else {
      log("MC 打开 — dump 树（找缩略图）")
      dumpTree(dockAX, depth: 0, maxDepth: 10)
      // 再等 0.8s dump 一次（等动画完成）
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
        log("MC 打开后 0.8s — 再次 dump")
        dumpTree(dockAX, depth: 0, maxDepth: 10)
      }
    }
  }
}

var observer: AXObserver?
let status = AXObserverCreate(dockPID, axCallback, &observer)
guard status == .success, let obs = observer else {
  log("❌ AXObserverCreate 失败: \(status.rawValue)"); exit(1)
}

let notifs = ["AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeShowDesktop", "AXExposeExit"]
for n in notifs {
  let s = AXObserverAddNotification(obs, dockAX, n as CFString, nil)
  log("注册 \(n): \(s == .success ? "成功" : "失败(\(s.rawValue))")")
}

CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
log("监听中… 30 秒后自动退出。请现在打开调度中心！")

// 30秒超时
DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
  log("30 秒到，退出。若期间无 🔔 通知，说明 AXExpose 在 macOS 27 上不再触发。")
  exit(0)
}

RunLoop.main.run()
