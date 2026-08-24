// Copyright 2026 Toolbox. All rights reserved.
//
// ClipboardModels.swift
// 剪切板模块 数据模型与常量（F1）

import Foundation
import AppKit

/// 剪切板历史条目
struct ClipboardItem: Identifiable, Equatable {
  /// 分类：与面板筛选（全部/文本/图片/链接）一一对应
  enum Category: Int {
    case text = 0
    case image = 1
    case link = 2

    /// 面板筛选文案
    var title: String {
      switch self {
      case .text: return "文本"
      case .image: return "图片"
      case .link: return "链接"
      }
    }
  }

  /// 数据库自增 id
  let id: Int64
  let category: Category
  /// 列表展示用的截断预览（≤previewLimit 字符）
  let preview: String
  /// 完整文本内容（写回剪贴板用；图片分类为 nil）
  let fullText: String?
  /// 图片落盘路径（仅图片分类有值）
  let imagePath: String?
  /// 内容字节数
  let byteSize: Int
  /// 复制来源应用 bundleID（尽力获取）
  let sourceApp: String?
  let createdAt: Date

  /// 内容哈希（去重主键）
  let contentHash: String
}

/// 剪切板模块级常量
enum ClipboardConstants {
  /// 写回剪贴板时打的内部标记类型：轮询读到它即跳过，防自捕获循环
  /// （仅针对本工具箱自己写回的内容，不是对用户复制内容的过滤——李工 2026-08-24 明确：
  /// 本工具为纯本地软件，任何用户复制内容都必须入库，禁止按内容类型/大小做规则过滤）
  static let internalMarkerType = "com.toolbox.clipboard.internal"
  /// 列表预览最大字符数
  static let previewLimit = 300
}
