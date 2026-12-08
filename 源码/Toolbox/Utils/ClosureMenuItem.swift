// Copyright 2026 Toolbox. All rights reserved.
//
// ClosureMenuItem.swift
// 通用闭包驱动 NSMenuItem，统一替代各模块内重复的 ClosureMenuItem 子类。

import AppKit

final class ClosureMenuItem: NSMenuItem {
  private let handler: () -> Void

  init(title: String, handler: @escaping () -> Void) {
    self.handler = handler
    super.init(title: title, action: #selector(trigger), keyEquivalent: "")
    self.target = self
  }

  @available(*, unavailable)
  required init(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  @objc private func trigger() {
    handler()
  }
}
