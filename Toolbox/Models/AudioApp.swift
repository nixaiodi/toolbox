// Copyright 2026 Toolbox. All rights reserved.
//
// AudioApp.swift
// 音频应用数据模型
//
// 表示一个正在使用音频的应用程序，包含进程信息、应用图标和音量设置。

import AppKit

/// 音频应用数据模型
struct AudioApp: Identifiable {
  /// 进程 PID（唯一标识）
  let id: Int32
  /// Bundle Identifier
  let bundleId: String
  /// 应用名称
  let name: String
  /// 应用图标（16x16）
  let icon: NSImage?
  /// 音量（0.0~1.0），默认跟随系统总音量
  var volume: Float
}
