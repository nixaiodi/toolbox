// Copyright 2026 Toolbox. All rights reserved.
//
// MissionControlProApp.swift
// 工具箱 应用入口
//
// SwiftUI App 协议入口，使用 @NSApplicationDelegateAdaptor 绑定 AppDelegate。
// body 仅包含 Settings scene，不创建 WindowGroup（菜单栏应用无主窗口）。

import SwiftUI

@main
struct MissionControlProApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

  var body: some Scene {
    Settings {
      EmptyView()
    }
  }
}
