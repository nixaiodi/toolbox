// Copyright 2026 Toolbox. All rights reserved.
// Derived in part from Exit (https://github.com/kadaliao/exit), MIT License.
//
// MCExitRenderer.swift
// Metal 纹理上传、占位/预览图生成与片元渲染编码器。

import AppKit
import Metal
import simd

/// Metal 渲染共享设施（不支持 Metal 的环境安全降级为 nil，不使用 fatalError）。
final class MCExitRenderer {
  static let shared = MCExitRenderer()

  let device: MTLDevice?
  let queue: MTLCommandQueue?

  private init() {
    let dev = MTLCreateSystemDefaultDevice()
    self.device = dev
    self.queue = dev?.makeCommandQueue()
  }

  var isAvailable: Bool {
    device != nil && queue != nil
  }

  /// 将 CGImage 上传为带 Mipmap 的预乘 BGRA 纹理（顶部行对应 uv.y == 0）。
  func makeTexture(from image: CGImage) -> MTLTexture? {
    guard let device, let queue else { return nil }
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return nil }

    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm,
      width: w,
      height: h,
      mipmapped: true
    )
    desc.usage = [.shaderRead]
    guard let texture = device.makeTexture(descriptor: desc) else { return nil }

    let bytesPerRow = w * 4
    var data = [UInt8](repeating: 0, count: bytesPerRow * h)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    let drawn: Bool = data.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(
        data: buf.baseAddress,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      ) else { return false }
      ctx.interpolationQuality = .high
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }

    texture.replace(
      region: MTLRegionMake2D(0, 0, w, h),
      mipmapLevel: 0,
      withBytes: data,
      bytesPerRow: bytesPerRow
    )
    if let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
      blit.generateMipmaps(for: texture)
      blit.endEncoding()
      cb.commit()
    }
    return texture
  }

  /// 编码单帧特效绘制。
  func encode(
    _ pipeline: MTLRenderPipelineState,
    uniforms: MCExitUniforms,
    texture: MTLTexture?,
    pass: MTLRenderPassDescriptor,
    commandBuffer: MTLCommandBuffer
  ) {
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    pass.colorAttachments[0].storeAction = .store
    guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
    var u = uniforms
    enc.setRenderPipelineState(pipeline)
    enc.setFragmentBytes(&u, length: MemoryLayout<MCExitUniforms>.stride, index: 0)
    enc.setFragmentTexture(texture, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
  }

  // MARK: - 兜底卡片与预览窗口绘制

  private static func drawImage(size: CGSize, scale: CGFloat, _ body: (CGContext) -> Void) -> CGImage? {
    let w = max(1, Int((size.width * scale).rounded()))
    let h = max(1, Int((size.height * scale).rounded()))
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ) else { return nil }
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    body(ctx)
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()
  }

  /// 抓帧失败或未授权限时，用应用图标与标题生成平滑占位卡片纹理。
  func makePlaceholderTexture(
    size: CGSize,
    scale: CGFloat,
    icon: NSImage?,
    title: String?,
    cornerRadius: CGFloat
  ) -> MTLTexture? {
    let safeSize = CGSize(width: max(size.width, 48), height: max(size.height, 48))
    let isDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    guard let img = Self.drawImage(size: safeSize, scale: min(max(scale, 1), 2), { _ in
      let bounds = CGRect(origin: .zero, size: safeSize)
      let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: cornerRadius, yRadius: cornerRadius)
      let colors = isDark
        ? [NSColor(white: 0.22, alpha: 0.96), NSColor(white: 0.13, alpha: 0.96)]
        : [NSColor(white: 0.98, alpha: 0.96), NSColor(white: 0.90, alpha: 0.96)]
      NSGradient(colors: colors)?.draw(in: shape, angle: -90)
      (isDark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.12)).setStroke()
      shape.lineWidth = 1
      shape.stroke()

      let side = min(min(safeSize.width, safeSize.height) * 0.38, 112)
      let iconRect = CGRect(
        x: (safeSize.width - side) / 2,
        y: (safeSize.height - side) / 2 - (safeSize.height > 120 ? 10 : 0),
        width: side,
        height: side
      )
      icon?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)

      if let title, !title.isEmpty, safeSize.height > 120 {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(
          in: CGRect(x: 16, y: iconRect.maxY + 10, width: safeSize.width - 32, height: 20),
          withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: isDark ? NSColor(white: 0.88, alpha: 1) : NSColor(white: 0.25, alpha: 1),
            .paragraphStyle: style,
          ]
        )
      }
    }) else { return nil }
    return makeTexture(from: img)
  }

  /// 设置面板「屏幕中央预览」专用示例窗口纹理。
  func makeDemoWindowTexture(size: CGSize, scale: CGFloat, cornerRadius: CGFloat) -> MTLTexture? {
    let isDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    guard let img = Self.drawImage(size: size, scale: min(max(scale, 1), 2), { _ in
      let bounds = CGRect(origin: .zero, size: size)
      let clip = NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius)
      clip.addClip()

      (isDark ? NSColor(calibratedWhite: 0.13, alpha: 1) : NSColor(calibratedWhite: 0.98, alpha: 1)).setFill()
      bounds.fill()

      let sidebar = CGRect(x: 0, y: 0, width: 150, height: size.height)
      (isDark ? NSColor(calibratedWhite: 0.18, alpha: 1) : NSColor(calibratedRed: 0.93, green: 0.94, blue: 0.96, alpha: 1)).setFill()
      sidebar.fill()

      let lights: [NSColor] = [
        NSColor(calibratedRed: 1.0, green: 0.37, blue: 0.34, alpha: 1),
        NSColor(calibratedRed: 1.0, green: 0.74, blue: 0.18, alpha: 1),
        NSColor(calibratedRed: 0.16, green: 0.79, blue: 0.25, alpha: 1),
      ]
      for (i, c) in lights.enumerated() {
        c.setFill()
        NSBezierPath(ovalIn: CGRect(x: 16 + CGFloat(i) * 18, y: 16, width: 11, height: 11)).fill()
      }

      let textColor = isDark ? NSColor(white: 0.9, alpha: 1) : NSColor(white: 0.2, alpha: 1)
      ("调度中心 · 关窗特效预览" as NSString).draw(at: CGPoint(x: 172, y: 20), withAttributes: [
        .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
        .foregroundColor: textColor,
      ])
      ("在调度中心内点击 × 或按 ⌘W / ⌘Q 触发" as NSString).draw(at: CGPoint(x: 172, y: 48), withAttributes: [
        .font: NSFont.systemFont(ofSize: 12),
        .foregroundColor: NSColor.secondaryLabelColor,
      ])

      let hero = CGRect(x: 172, y: 80, width: size.width - 196, height: size.height - 106)
      NSGradient(colors: [
        NSColor(calibratedRed: 0.18, green: 0.36, blue: 0.76, alpha: 1),
        NSColor(calibratedRed: 0.85, green: 0.38, blue: 0.48, alpha: 1),
        NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.38, alpha: 1),
      ])?.draw(in: NSBezierPath(roundedRect: hero, xRadius: 12, yRadius: 12), angle: -45)
    }) else { return nil }
    return makeTexture(from: img)
  }
}
