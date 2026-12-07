import Foundation
import CoreGraphics
import CoreImage
import AppKit

/// 标注渲染器：把归一化标注绘制到像素画布（CGContext）。
///
/// 坐标纪律（AGENTS.md 决策 2026-08-23 的延伸）：
/// - 标注 points 为选区内归一化坐标，**y 向下**（与覆盖层视图一致）；
/// - 位图 CGContext 原生空间 **y 向上**；本渲染器全部用手工换算
///   （y_raw = rect.maxY - ly * rect.height），不使用任何 CTM 翻转技巧，
///   从机制上杜绝预览/导出上下颠倒类 bug。
public enum AnnotationRenderer {

    /// 把标注合成进裁剪后的成图（离主线程调用）。
    ///
    /// 橡皮擦语义（2026-08-24 像素化重构 + 时序栈修正）：
    /// 标注层 = 一张按时间顺序解释的画布。视觉标注依序 sourceOver 绘制；
    /// 橡皮擦笔画在其所在位置对**当时已存在的内容**做 destinationOut 抠洞——
    /// 之后新画的标注浮在洞上不受影响。像素级精确：擦过的露出原图，
    /// 未经过的一个不动；所有工具同一逻辑，不拆分、不整体删除。
    /// 无擦除笔画时走旧单通道直绘路径，位级行为与历史版本一致。
    public static func composite(base: CGImage,
                                 annotations: [Annotation],
                                 selectionPointWidth: CGFloat,
                                 mosaicImage: CGImage?,
                                 mosaicImages: [MosaicStyle: CGImage]? = nil) -> CGImage? {
        let w = base.width, h = base.height
        let canvasRect = CGRect(x: 0, y: 0, width: w, height: h)
        let scale = CGFloat(w) / max(selectionPointWidth, 1)
        guard let ctx = makeContext(width: w, height: h, colorSpace: base.colorSpace) else { return nil }
        ctx.draw(base, in: canvasRect)

        let resolvedMosaics: [MosaicStyle: CGImage]?
        if annotations.contains(where: { $0.kind == .callout }),
           mosaicImages?[.blur] == nil,
           let blurBase = styledMosaic(base, style: .blur) {
            var merged = mosaicImages ?? [:]
            merged[.blur] = blurBase
            resolvedMosaics = merged
        } else {
            resolvedMosaics = mosaicImages
        }

        let hasErase = annotations.contains { $0.kind == .eraser }
        if hasErase {
            // 两通道：透明叠加层绘制 → 抠洞 → 盖回底图
            guard let layer = annotationLayer(annotations: annotations,
                                              canvasRect: canvasRect,
                                              scale: scale,
                                              mosaicImage: mosaicImage,
                                              mosaicImages: resolvedMosaics,
                                              colorSpace: base.colorSpace) else { return nil }
            ctx.draw(layer, in: canvasRect)
        } else {
            drawAnnotations(items: annotations, in: ctx,
                            canvasRect: canvasRect, pointToPixel: scale,
                            mosaicImage: mosaicImage,
                            mosaicImages: resolvedMosaics)
        }
        return ctx.makeImage()
    }

    /// 透明底标注叠加层（预览/两通道合成共用）：按栈序绘制+抠洞。
    public static func overlay(annotations: [Annotation],
                               size: CGSize,
                               selectionPointWidth: CGFloat,
                               mosaicImage: CGImage?,
                               mosaicImages: [MosaicStyle: CGImage]? = nil) -> CGImage? {
        let canvasRect = CGRect(origin: .zero, size: size)
        return annotationLayer(annotations: annotations,
                               canvasRect: canvasRect,
                               scale: size.width / max(selectionPointWidth, 1),
                               mosaicImage: mosaicImage,
                               mosaicImages: mosaicImages)
    }

    /// 核心通道：在透明上下文按栈序解释全部标注（视觉绘制与抠洞交错）。
    private static func annotationLayer(annotations: [Annotation],
                                        canvasRect: CGRect,
                                        scale: CGFloat,
                                        mosaicImage: CGImage?,
                                        mosaicImages: [MosaicStyle: CGImage]? = nil,
                                        colorSpace: CGColorSpace? = nil) -> CGImage? {
        guard let ctx = makeContext(width: Int(canvasRect.width),
                                    height: Int(canvasRect.height),
                                    colorSpace: colorSpace) else { return nil }
        renderStack(items: annotations, in: ctx,
                    canvasRect: canvasRect, scale: scale,
                    mosaicImage: mosaicImage, mosaicImages: mosaicImages)
        return ctx.makeImage()
    }

    /// 共享 CoreImage 上下文：复用 GPU 渲染管线，避免每次生成马赛克重建昂贵上下文，零常驻定时器
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 精致马赛克底图生成（默认走精美像素格；支持 .pixel / .blur / .crystal 三套风格）。
    /// 彻底去除旧版暗灰脏遮罩，改用 CoreImage `clampedToExtent` 防止边界发黑，并辅以微饱和提纯。
    public static func pixelated(_ image: CGImage, block: Int = 14) -> CGImage? {
        styledMosaic(image, style: .pixel, cellSize: CGFloat(max(8, block)))
    }

    /// 按风格生成打码底图（离主线程调用）：
    /// - `.pixel`：饱满取色像素格 + 轻微柔光晶格线，通透不发灰
    /// - `.blur`：平滑高斯毛玻璃模糊（CleanShot X 经典默认感）
    /// - `.crystal`：几何多边形琉璃晶体
    public static func styledMosaic(_ image: CGImage,
                                    style: MosaicStyle,
                                    cellSize: CGFloat = 16) -> CGImage? {
        let ciInput = CIImage(cgImage: image)
        let extent = ciInput.extent
        guard !extent.isEmpty else { return nil }

        // 先 clampedToExtent 防止滤镜边缘采样到透明黑底产生黑边
        let clamped = ciInput.clampedToExtent()
        let filtered: CIImage?

        switch style {
        case .pixel:
            let scaleVal = max(8, cellSize)
            if let pix = CIFilter(name: "CIPixellate") {
                pix.setValue(clamped, forKey: kCIInputImageKey)
                pix.setValue(CIVector(x: extent.midX, y: extent.midY), forKey: kCIInputCenterKey)
                pix.setValue(scaleVal, forKey: kCIInputScaleKey)
                if let out = pix.outputImage?.cropped(to: extent) {
                    // 轻微提升色彩通透度（饱和度 +6%），告别死气沉沉的灰块感
                    if let sat = CIFilter(name: "CIColorControls") {
                        sat.setValue(out, forKey: kCIInputImageKey)
                        sat.setValue(1.06, forKey: kCIInputSaturationKey)
                        sat.setValue(0.015, forKey: kCIInputBrightnessKey)
                        filtered = sat.outputImage?.cropped(to: extent) ?? out
                    } else {
                        filtered = out
                    }
                } else {
                    filtered = nil
                }
            } else {
                filtered = nil
            }

        case .blur:
            let radius = max(10, cellSize * 1.05)
            if let blur = CIFilter(name: "CIGaussianBlur") {
                blur.setValue(clamped, forKey: kCIInputImageKey)
                blur.setValue(radius, forKey: kCIInputRadiusKey)
                if let out = blur.outputImage?.cropped(to: extent) {
                    if let tone = CIFilter(name: "CIColorControls") {
                        tone.setValue(out, forKey: kCIInputImageKey)
                        tone.setValue(1.05, forKey: kCIInputSaturationKey)
                        tone.setValue(0.02, forKey: kCIInputBrightnessKey)
                        filtered = tone.outputImage?.cropped(to: extent) ?? out
                    } else {
                        filtered = out
                    }
                } else {
                    filtered = nil
                }
            } else {
                filtered = nil
            }

        case .crystal:
            let radius = max(12, cellSize * 1.35)
            if let cry = CIFilter(name: "CICrystallize") {
                cry.setValue(clamped, forKey: kCIInputImageKey)
                cry.setValue(CIVector(x: extent.midX, y: extent.midY), forKey: kCIInputCenterKey)
                cry.setValue(radius, forKey: kCIInputRadiusKey)
                filtered = cry.outputImage?.cropped(to: extent)
            } else {
                filtered = nil
            }
        }

        if let ciOut = filtered,
           let cgOut = sharedCIContext.createCGImage(ciOut, from: extent,
                                                     format: .RGBA8,
                                                     colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)) {
            if style == .pixel {
                return applySubtleGridBevel(cgOut, step: max(8, cellSize)) ?? cgOut
            }
            return cgOut
        }

        // 极端环境下 CoreImage 不可用时的纯 CG 兜底
        let smallW = max(1, image.width / max(4, Int(cellSize)))
        let smallH = max(1, image.height / max(4, Int(cellSize)))
        guard let down = makeContext(width: smallW, height: smallH, colorSpace: image.colorSpace),
              let up = makeContext(width: image.width, height: image.height, colorSpace: image.colorSpace)
        else { return nil }
        down.interpolationQuality = .medium
        down.draw(image, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        guard let small = down.makeImage() else { return nil }
        up.interpolationQuality = .none
        up.draw(small, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return up.makeImage()
    }

    /// 为像素格叠一层极克制的晶格高光细丝，使色块呈现细腻的玻璃砖质感
    private static func applySubtleGridBevel(_ img: CGImage, step: CGFloat) -> CGImage? {
        let w = img.width, h = img.height
        guard step >= 10, let ctx = makeContext(width: w, height: h, colorSpace: img.colorSpace) else {
            return nil
        }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setLineWidth(1.0)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06))
        var x = step
        while x < CGFloat(w) {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: CGFloat(h)))
            x += step
        }
        var y = step
        while y < CGFloat(h) {
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: CGFloat(w), y: y))
            y += step
        }
        ctx.strokePath()
        return ctx.makeImage()
    }

    // MARK: - 核心

    /// 时序栈解释（有橡皮擦时使用）：视觉标注与抠洞按数组顺序交错执行，
    /// 橡皮擦只影响它之前绘制的内容——擦除后再标注不受影响。
    private static func renderStack(items: [Annotation],
                                    in ctx: CGContext,
                                    canvasRect: CGRect,
                                    scale: CGFloat,
                                    mosaicImage: CGImage?,
                                    mosaicImages: [MosaicStyle: CGImage]? = nil) {
        setAnnotationShadow(ctx, scale: scale)
        for item in items {
            if item.kind == .eraser {
                applySingleEraser(item, in: ctx, canvasRect: canvasRect, scale: scale)
            } else {
                drawSingleItem(item, in: ctx,
                               canvasRect: canvasRect, pointToPixel: scale,
                               mosaicImage: mosaicImage, mosaicImages: mosaicImages)
            }
        }
    }

    /// 旧单通道直绘（无橡皮擦时使用）：跳过擦除项逐项绘制，位级行为与历史版本一致。
    static func drawAnnotations(items: [Annotation],
                                in ctx: CGContext,
                                canvasRect: CGRect,
                                pointToPixel scale: CGFloat,
                                mosaicImage: CGImage?,
                                mosaicImages: [MosaicStyle: CGImage]? = nil) {
        setAnnotationShadow(ctx, scale: scale)
        for item in items where item.kind != .eraser {
            drawSingleItem(item, in: ctx,
                           canvasRect: canvasRect, pointToPixel: scale,
                           mosaicImage: mosaicImage, mosaicImages: mosaicImages)
        }
    }

    /// 阴影：让标注在任何背景上都有辨识度（CleanShot 风格）
    private static func setAnnotationShadow(_ ctx: CGContext, scale: CGFloat = 1) {
        let s = max(1, scale)
        ctx.setShadow(offset: CGSize(width: 1.5 * s, height: -1.5 * s), blur: 2.5 * s,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.30))
    }

    /// 单项绘制。canvasRect 为该画布内的目标矩形（原始坐标，y 向上）；
    /// 标注逻辑坐标 y 向下映射到该矩形内。mosaicImage 必须与 canvasRect 同尺寸。
    private static func drawSingleItem(_ item: Annotation,
                                       in ctx: CGContext,
                                       canvasRect: CGRect,
                                       pointToPixel scale: CGFloat,
                                       mosaicImage: CGImage?,
                                       mosaicImages: [MosaicStyle: CGImage]? = nil) {

        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: canvasRect.minX + p.x * canvasRect.width,
                    y: canvasRect.maxY - p.y * canvasRect.height)   // y 向下 → y 向上
        }

        let color = Palette.cgColor(item.colorIndex)
        let lw = max(1, item.width * scale)

        switch item.kind {
            case .mosaic where item.mosaicRect:
                // 方框打码：微圆角裁剪 + 柔和边缘细丝，质感通透不生硬
                guard let mi = mosaicImages?[item.mosaicStyle] ?? mosaicImage else { break }
                let p0 = px(item.points[0]), p1 = px(item.points[1])
                let r = CGRect(x: min(p0.x,p1.x), y: min(p0.y,p1.y),
                               width: abs(p1.x-p0.x), height: abs(p1.y-p0.y))
                guard r.width > 2, r.height > 2 else { break }
                let cr = min(6 * scale, min(r.width, r.height) * 0.25)
                let roundPath = CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil)
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)
                ctx.addPath(roundPath)
                ctx.clip()
                ctx.interpolationQuality = item.mosaicStyle == .pixel ? .none : .medium
                ctx.draw(mi, in: canvasRect)
                ctx.restoreGState()
                // 极细玻璃边缘勾勒，让白底打码区域轮廓优雅可辨
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)
                ctx.addPath(roundPath)
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
                ctx.setLineWidth(max(0.8, 0.8 * scale))
                ctx.strokePath()
                ctx.restoreGState()
            case .arrow:
                // 经典款：圆帽线条 + 实心三角头（用户指定回归此样式）
                guard item.points.count >= 2 else { break }
                let from = px(item.points[0]), to = px(item.points[item.points.count - 1])
                if item.arrowAsLine {
                    // F4-12 直线形态：无头，全段描边（含多段拆分后的最后一段）
                    ctx.setStrokeColor(color)
                    ctx.setLineWidth(lw)
                    ctx.setLineCap(.round)
                    ctx.move(to: from)
                    for i in 1..<item.points.count { ctx.addLine(to: px(item.points[i])) }
                    ctx.strokePath()
                    break
                }
                // 折线主体（拆分擦除后可能 >2 点）：完整绘制每一段
                if item.points.count > 2 {
                    ctx.setStrokeColor(color); ctx.setLineWidth(lw); ctx.setLineCap(.round)
                    ctx.move(to: from)
                    for i in 1..<(item.points.count - 1) { ctx.addLine(to: px(item.points[i])) }
                    ctx.strokePath()
                }
                let prev = px(item.points[item.points.count - 2])
                let segLen = hypot(to.x - prev.x, to.y - prev.y)
                let angle = atan2(to.y - prev.y, to.x - prev.x)
                // 短箭头防杆身反向穿出三角头底边：长度不足时等比缩减头长
                let head = min(lw * 3.4, max(lw * 1.4, segLen * 0.65))
                let base = CGPoint(x: to.x - head * cos(angle), y: to.y - head * sin(angle))
                if segLen > head {
                    ctx.setStrokeColor(color)
                    ctx.setLineWidth(lw)
                    ctx.setLineCap(.round)
                    ctx.move(to: prev); ctx.addLine(to: base); ctx.strokePath()
                }
                let a1 = CGPoint(x: to.x - head * cos(angle - 0.45), y: to.y - head * sin(angle - 0.45))
                let a2 = CGPoint(x: to.x - head * cos(angle + 0.45), y: to.y - head * sin(angle + 0.45))
                ctx.setFillColor(color)
                ctx.beginPath()
                ctx.move(to: to); ctx.addLine(to: a1); ctx.addLine(to: a2); ctx.closePath()
                ctx.fillPath()

            case .rectangle:
                guard item.points.count >= 2 else { break }
                let p0 = px(item.points[0]), p1 = px(item.points[1])
                let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                               width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
                ctx.setStrokeColor(color)
                ctx.setLineWidth(lw)
                if item.rectAsEllipse {
                    ctx.strokeEllipse(in: r)   // F4-12 圆形态：内切椭圆描边
                } else {
                    ctx.addPath(CGPath(roundedRect: r, cornerWidth: lw * 1.4, cornerHeight: lw * 1.4, transform: nil))
                }
                ctx.strokePath()

            case .text:
                guard let text = item.text?.isEmpty == false ? item.text : nil,
                      item.points.count >= 1 else { break }
                let top = px(item.points[0])          // 视觉左上角
                // 字号绑定 width（默认 5 → 18*scale，与历史版本位级一致）；
                // 绑定后文字标注可通过滚轮/选中调整缩放
                let fontSize = max(9, item.width * 3.6) * scale
                let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor(cgColor: color) ?? .black,
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
                // 锚点=文字块左上：基线 = top - ascent（原始空间 y 向上）
                ctx.textPosition = CGPoint(x: top.x, y: top.y - font.ascender)
                CTLineDraw(line, ctx)

            case .mosaic:
                guard let mi = mosaicImages?[item.mosaicStyle] ?? mosaicImage,
                      item.points.count >= 2 else { break }
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)   // 像素块面不需要投影
                ctx.addLines(between: item.points.map(px))
                ctx.setLineWidth(max(lw * 3, 8))
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.replacePathWithStrokedPath()
                ctx.clip()
                ctx.interpolationQuality = item.mosaicStyle == .pixel ? .none : .medium
                ctx.draw(mi, in: canvasRect)
                ctx.restoreGState()

            case .eraser:
                // 非视觉标注：由 applySingleEraser 按栈序做 destinationOut 抠洞。
                // 光标指示环属 UI 反馈，画在 SelectionView 视图层，不进入渲染管线。
                break

            case .counter:
                guard let value = item.counterValue, item.points.count >= 1 else { break }
                let center = px(item.points[0])
                let radius = max(9, lw * 2.4)
                ctx.setFillColor(color)
                ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                           width: radius * 2, height: radius * 2))
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
                ctx.setLineWidth(max(1.5, lw * 0.28))
                ctx.strokeEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                             width: radius * 2, height: radius * 2))
                let fontSize = radius * 1.25
                let font = NSFont.boldSystemFont(ofSize: fontSize)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\(value)", attributes: attrs))
                let b = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
                ctx.textPosition = CGPoint(x: center.x - b.midX, y: center.y - b.midY)
                CTLineDraw(line, ctx)

            case .callout:
                // 注释气泡（F4-9；2026-08-29 方案④重做）：深色圆角框（固定圆角 10）+ 色板色文字
                // + iMessage 迷你圆头尾（固定形状，指向红点）+ 小锚点红点（封顶约句号大小），
                // 整体无投影。绘制顺序：尾(填充+圆角描边) → 框体(盖住尾基座遮缝) → 文字 → 红点。
                guard let text = item.text?.isEmpty == false ? item.text : nil,
                      item.points.count >= 2 else { break }
                let anchorRaw = px(item.points[0])
                let originRaw = px(item.points[1])            // 框视觉左上角（y-up 同名点）
                let fs = CalloutLayout.fontSize(strokeWidth: item.width) * scale
                // 尺寸自愈（2026-08-29 用户实测三问题根治）：
                // 宽度=冻结的换行宽度（保留用户看到的换行版式）；高度=按当前字号实时重测——
                // 字号被滚轮改过而框未跟上、或 TextKit/CT 行高亚像素差致整行被丢弃时，
                // 框高永远装得下文字（修复文字隐形 / 文字溢出框外）。
                let storedSize = item.calloutBoxSize.map { CGSize(width: $0.width * scale, height: $0.height * scale) }
                // 优先用框体中心点推导方位，与视图编辑期同源，避免左/右侧高框误判为上方
                let roughSize = storedSize ?? CGSize(width: CalloutLayout.minBoxWidth * scale, height: fs * 1.6)
                let roughBox = CGRect(x: originRaw.x, y: originRaw.y - roughSize.height,
                                      width: roughSize.width, height: roughSize.height)
                let side = CalloutLayout.derivedSide(anchor: anchorRaw, boxRect: roughBox, isYUp: true)
                let width: CGFloat
                if let storedW = storedSize?.width, storedW > 1 {
                    width = max(storedW, CalloutLayout.minBoxWidth * scale)
                } else {
                    // 兜底（历史数据无冻结尺寸）：按内容重测
                    let maxW = CalloutLayout.availableWidth(for: side, anchorView: anchorRaw,
                                                            selectionBounds: canvasRect)
                    width = CalloutLayout.boxSize(text: text, fontSize: fs, maxWidth: maxW).width
                }
                let size = CGSize(width: width,
                                  height: CalloutLayout.fitHeight(text: text, fontSize: fs, boxWidth: width))
                // 位置：朝锚点那条边保持不动（高度变化只向远离锚点方向伸展，红点不脱节）
                var boxTopY = originRaw.y
                if side == .top, let oldH = storedSize?.height {
                    boxTopY = originRaw.y - oldH + size.height   // 底边贴锚（框在锚点上方），向上伸缩
                }
                let box = CGRect(x: originRaw.x, y: boxTopY - size.height,
                                 width: size.width, height: size.height)
                let glassBase = mosaicImages?[.blur]
                drawCalloutBubble(in: ctx,
                                  box: box,
                                  anchor: anchorRaw,
                                  scale: scale,
                                  glassBackdrop: glassBase,
                                  backdropRect: canvasRect)

                // 多行文字（色板色，黑回落白）：CTFramesetter 从内框顶部向下排版
                ctx.saveGState()
                let font = NSFont.systemFont(ofSize: fs, weight: .semibold)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: CalloutLayout.textColor(paletteIndex: item.colorIndex)]
                let setter = CTFramesetterCreateWithAttributedString(
                    NSAttributedString(string: text, attributes: attrs))
                let inner = box.insetBy(dx: CalloutLayout.hPadding(fontSize: fs),
                                        dy: CalloutLayout.vPadding(fontSize: fs))
                let framePath = CGPath(rect: inner, transform: nil)
                let frame = CTFramesetterCreateFrame(
                    setter, CFRange(location: 0, length: (text as NSString).length),
                    framePath, nil)
                // 兜底保险（2026-08-29 复发根治）：CT 在极端字号/内框高下可能判定"一行放不进去"
                // 而把整帧丢弃（CTFrameGetLines 为空）→ 黑框有、文字无。此时退化为用 CTLineDraw
                // 直接画首行，保证文字永不静默消失（行高冗余已由 fitHeight 补足，此为最后防线）。
                let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
                if lines.isEmpty {
                    // CTLineCreateWithAttributedString 返回非可选 CTLine
                    let line = CTLineCreateWithAttributedString(
                        NSAttributedString(string: text, attributes: attrs))
                    let baseline = inner.maxY - font.ascender
                    ctx.textPosition = CGPoint(x: inner.minX, y: baseline)
                    CTLineDraw(line, ctx)
                } else {
                    CTFrameDraw(frame, ctx)
                }

                // 锚点红点（色板色 + 白描边）：尺寸封顶约句号大小，不随字号狂涨
                let dotR = CalloutLayout.dotRadius(
                    fontSize: CalloutLayout.fontSize(strokeWidth: item.width)) * scale
                ctx.setFillColor(color)
                ctx.fillEllipse(in: CGRect(x: anchorRaw.x - dotR, y: anchorRaw.y - dotR,
                                           width: dotR * 2, height: dotR * 2))
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
                ctx.setLineWidth(max(1.2, lw * 0.24))
                ctx.strokeEllipse(in: CGRect(x: anchorRaw.x - dotR, y: anchorRaw.y - dotR,
                                             width: dotR * 2, height: dotR * 2))
                ctx.restoreGState()   // 恢复共享阴影（gstate 配对）
            }
    }

    /// 绘制一体成型的工具栏同款液态玻璃气泡（框体 + 尾巴 + 磨砂透底 + 白色外高光边 + 漂浮投影）。
    /// 由最终合成渲染与实时编辑预览共同调用：内部采用单一不透明轮廓蒙版着色，外轮廓采用内挖空描边，
    /// 从机制上彻底消除半透明状态下尾巴与框体交界处的叠色黑影，并保持与工具栏高度一致的质感。
    public static func drawCalloutBubble(in ctx: CGContext,
                                         box: CGRect,
                                         anchor: CGPoint,
                                         scale: CGFloat,
                                         glassBackdrop: CGImage? = nil,
                                         backdropRect: CGRect = .zero) {
        let cr = CalloutLayout.cornerRadius(fontSize: 18) * scale
        let attach = CalloutLayout.tailAttach(dot: anchor, boxRect: box)
        let swoosh = CalloutLayout.tailSwoosh(attach: attach, dot: anchor)

        let tailPath = CGMutablePath()
        tailPath.move(to: swoosh.base1)
        tailPath.addQuadCurve(to: swoosh.tip, control: swoosh.ctrl1)
        tailPath.addQuadCurve(to: swoosh.base2, control: swoosh.ctrl2)
        tailPath.closeSubpath()

        let body = CGMutablePath()
        body.addRoundedRect(in: box, cornerWidth: cr, cornerHeight: cr)
        let cardBounds = box.union(tailPath.boundingBoxOfPath).insetBy(dx: -8 * scale, dy: -8 * scale)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2 * scale),
                      blur: 6 * scale,
                      color: CGColor(srgbRed: 0.02, green: 0.03, blue: 0.08, alpha: 0.28))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        // 1) 外缘纯白玻璃发丝高光：先画外扩轮廓，再 .clear 挖去内部主体，只留最外一圈 1pt 高光
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setStrokeColor(CalloutLayout.bubbleRimCGColor)
        ctx.setLineJoin(.round)
        ctx.setLineWidth((CalloutLayout.tailRounding * 2 + 2.0) * scale)
        ctx.addPath(tailPath)
        ctx.strokePath()
        ctx.setLineWidth(2.0 * scale)
        ctx.addPath(body)
        ctx.strokePath()

        ctx.setBlendMode(.clear)
        let erase = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        ctx.setFillColor(erase)
        ctx.setStrokeColor(erase)
        ctx.addPath(tailPath)
        ctx.fillPath()
        ctx.setLineWidth(CalloutLayout.tailRounding * 2 * scale)
        ctx.addPath(tailPath)
        ctx.strokePath()
        ctx.addPath(body)
        ctx.fillPath()
        ctx.endTransparencyLayer()

        // 2) 主体玻璃填充：先建立 100% 不透明无缝形状蒙版，再一次性填充磨砂底层与工具栏同色染色层
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let opaqueMask = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        ctx.setFillColor(opaqueMask)
        ctx.setStrokeColor(opaqueMask)
        ctx.setLineJoin(.round)
        ctx.addPath(tailPath)
        ctx.fillPath()
        ctx.setLineWidth(CalloutLayout.tailRounding * 2 * scale)
        ctx.addPath(tailPath)
        ctx.strokePath()
        ctx.addPath(body)
        ctx.fillPath()

        if let glassBackdrop, !backdropRect.isEmpty {
            ctx.setBlendMode(.sourceIn)
            ctx.draw(glassBackdrop, in: backdropRect)

            ctx.setBlendMode(.sourceAtop)
            ctx.setFillColor(CalloutLayout.bubbleFillCGColor)
            ctx.fill(cardBounds)

            if let grad = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12),
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.00),
                ] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.saveGState()
                ctx.clip(to: cardBounds)
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: cardBounds.midX, y: cardBounds.maxY),
                    end: CGPoint(x: cardBounds.midX, y: cardBounds.midY),
                    options: []
                )
                ctx.restoreGState()
            }
        } else {
            ctx.setBlendMode(.sourceIn)
            ctx.setFillColor(CalloutLayout.bubbleFallbackFillCGColor)
            ctx.fill(cardBounds)
        }
        ctx.endTransparencyLayer()

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    // MARK: - 橡皮擦（像素语义，按栈序单项抠洞）

    /// 画笔直径（点）→ 像素：约为标注线宽的 2.2 倍，与旧版手感一致；最小 8px 保证可用性。
    fileprivate static func brushLineWidth(pointsWidth: CGFloat, scale: CGFloat) -> CGFloat {
        max(pointsWidth * 2.2, 8) * scale
    }

    /// 单条擦除笔画的 destinationOut 抠洞：画笔=圆帽折线描边，框选=矩形填充。
    /// 只影响调用方上下文当前已有内容（时序上先于此笔画绘制的部分），
    /// 底图在另一通道，天然不被擦伤。
    private static func applySingleEraser(_ item: Annotation,
                                          in ctx: CGContext,
                                          canvasRect: CGRect,
                                          scale: CGFloat) {
        guard item.kind == .eraser, !item.points.isEmpty else { return }

        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: canvasRect.minX + p.x * canvasRect.width,
                    y: canvasRect.maxY - p.y * canvasRect.height)   // y 向下 → y 向上
        }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setBlendMode(.destinationOut)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        // destinationOut 只取源 alpha，颜色分量无关；用不透明色确保完全擦除
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))

        let lw = brushLineWidth(pointsWidth: item.width, scale: scale)
        if item.eraserRect {
            // 框选：矩形内全部擦除
            guard item.points.count >= 2 else { return }
            let p0 = px(item.points[0]), p1 = px(item.points[1])
            let r = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                           width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
            guard r.width >= 1, r.height >= 1 else { return }
            ctx.fill(r)
        } else {
            // 画笔：沿轨迹折线抠出圆帽通道
            let path = CGMutablePath()
            path.move(to: px(item.points[0]))
            for p in item.points.dropFirst() { path.addLine(to: px(p)) }
            ctx.addPath(path)
            ctx.setLineWidth(lw)
            ctx.strokePath()
            // 单点轻点：round cap 对零长度路径可能不落墨，补一个实心圆点
            if item.points.count == 1 {
                let c = px(item.points[0])
                ctx.fillEllipse(in: CGRect(x: c.x - lw / 2, y: c.y - lw / 2,
                                           width: lw, height: lw))
            }
        }
    }

    private static func makeContext(width: Int, height: Int, colorSpace: CGColorSpace? = nil) -> CGContext? {
        if let cs = colorSpace, cs.model == .rgb,
           let ctx = CGContext(data: nil, width: width, height: height,
                               bitsPerComponent: 8, bytesPerRow: 0,
                               space: cs,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            return ctx
        }
        return CGContext(data: nil, width: width, height: height,
                         bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}
