// Copyright 2026 Toolbox. All rights reserved.
// Derived in part from Exit (https://github.com/kadaliao/exit), MIT License.
//
// MCExitSnapshotBridge.swift
// 调度中心按需单窗抓帧桥接：无常驻定时器和长驻内存缓存，
// 仅在关窗/退应用动作触发时为当前窗口抓一次纹理（硬超时兜底，绝不拖慢关闭响应）。

import AppKit
import Metal
import ScreenCaptureKit

private final class SnapshotBox: @unchecked Sendable {
  var texture: MTLTexture?
}

final class MCExitSnapshotBridge {

  /// 针对给定 `windowID` 抓取单窗纹理；超时（默认 0.12s）或无权限时快速返回 nil。
  func captureWindowTexture(
    windowID: CGWindowID,
    timeout: TimeInterval = 0.12,
    completion: @escaping (MTLTexture?) -> Void
  ) {
    guard windowID > 0,
          CGPreflightScreenCaptureAccess(),
          MCExitRenderer.shared.isAvailable else {
      completion(nil)
      return
    }

    let lock = NSLock()
    var finished = false
    let finish: (MTLTexture?) -> Void = { tex in
      lock.lock()
      let shouldDeliver = !finished
      if shouldDeliver { finished = true }
      lock.unlock()
      guard shouldDeliver else { return }
      DispatchQueue.main.async {
        completion(tex)
      }
    }

    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + timeout) {
      finish(nil)
    }

    Task.detached(priority: .userInitiated) {
      let box = SnapshotBox()
      box.texture = await Self.performSingleCapture(windowID: windowID)
      finish(box.texture)
    }
  }

  private static func performSingleCapture(windowID: CGWindowID) async -> MTLTexture? {
    do {
      let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
      guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
        return nil
      }

      let filter = SCContentFilter(desktopIndependentWindow: window)
      let config = SCStreamConfiguration()
      let scale = CGFloat(filter.pointPixelScale)
      var w = filter.contentRect.width * scale
      var h = filter.contentRect.height * scale
      // 调度中心场景是缩略图尺寸，将最大边限制到 1600px 以加快上传与降低显存峰值
      let maxDim: CGFloat = 1600
      if max(w, h) > maxDim {
        let k = maxDim / max(w, h)
        w *= k
        h *= k
      }
      guard w >= 8, h >= 8 else { return nil }

      config.width = Int(w)
      config.height = Int(h)
      config.showsCursor = false
      config.ignoreShadowsSingleWindow = true
      config.shouldBeOpaque = false
      config.captureResolution = .best
      config.colorSpaceName = CGColorSpace.sRGB
      config.pixelFormat = kCVPixelFormatType_32BGRA

      let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
      return MCExitRenderer.shared.makeTexture(from: image)
    } catch {
      Logger.debug("MCExit capture skipped for wid=\(windowID): \(error.localizedDescription)", module: "MCExit")
      return nil
    }
  }
}
