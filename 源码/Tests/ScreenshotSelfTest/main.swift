// 微型自测运行器（ADR-002）：CLT 无 XCTest/Swift Testing。
// 用法: swift run SelfTest  —— 全部通过退出码 0，任一失败退出码 1 并打印明细。
import Foundation
import CoreGraphics




import AppKit


nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var passed = 0

func check(_ condition: Bool, _ name: String) {
    if condition {
        passed += 1
        print("  ✓ \(name)")
    } else {
        failures.append(name)
        print("  ✗ \(name)")
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ name: String) {
    let ok = (a == b)
    if !ok { print("    期望 \(b)，实际 \(a)") }
    check(ok, name)
}

func approx(_ a: CGFloat, _ b: CGFloat, _ eps: CGFloat = 1e-6) -> Bool { abs(a - b) < eps }

// 主屏：1920×1080@1x，原点 (0,0)
let mainHD = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), scaleFactor: 1)
// 副屏：1512×982@2x，主屏右侧
let retinaRight = ScreenGeometry(frame: CGRect(x: 1920, y: 0, width: 1512, height: 982), scaleFactor: 2)
// 副屏：1280×720@2x，主屏上方
let retinaAbove = ScreenGeometry(frame: CGRect(x: 0, y: 1080, width: 1280, height: 720), scaleFactor: 2)

print("== 全局 → 屏内 ==")
expectEqual(
    CoordinateMapper.localRect(fromGlobal: CGRect(x: 100, y: 200, width: 300, height: 150), in: mainHD),
    CGRect(x: 100, y: 200, width: 300, height: 150),
    "主屏内 rect 原样映射"
)
expectEqual(
    CoordinateMapper.localRect(fromGlobal: CGRect(x: 2020, y: 100, width: 400, height: 300), in: retinaRight),
    CGRect(x: 100, y: 100, width: 400, height: 300),
    "副屏扣除全局原点"
)
expectEqual(
    CoordinateMapper.localRect(fromGlobal: CGRect(x: 1800, y: 0, width: 500, height: 500), in: retinaRight),
    // 全局 [1800,2300] ∩ 屏幕 [1920,3432] = [1920,2300]，宽 380
    CGRect(x: 0, y: 0, width: 380, height: 500),
    "跨屏边界裁剪为交集"
)
check(
    CoordinateMapper.localRect(fromGlobal: CGRect(x: 0, y: 0, width: 10, height: 10), in: retinaAbove) == nil,
    "无交集返回 nil"
)

print("== 全局 → 像素 ==")
expectEqual(
    CoordinateMapper.pixelRect(fromGlobal: CGRect(x: 1960, y: 40, width: 100, height: 50), on: retinaRight),
    CGRect(x: 80, y: 80, width: 200, height: 100),
    "按 scaleFactor 缩放"
)

print("== 像素 ↔ 全局 往返 ==")
let original = CGRect(x: 2000, y: 60, width: 220, height: 140)
if let pixel = CoordinateMapper.pixelRect(fromGlobal: original, on: retinaRight) {
    expectEqual(CoordinateMapper.globalRect(fromPixel: pixel, geometry: retinaRight), original, "往返一致")
} else {
    check(false, "像素转换不应为 nil")
}

print("== 视图 → 像素（y 翻转）==")
expectEqual(
    CoordinateMapper.pixelRect(fromViewRect: CGRect(x: 100, y: 0, width: 200, height: 100),
                               viewSize: CGSize(width: 1512, height: 982),
                               imageSize: CGSize(width: 3024, height: 1964)),
    CGRect(x: 200, y: 1764, width: 400, height: 200),
    "视图顶部选区 → 图像底部像素"
)
let nonUniform = CoordinateMapper.pixelRect(fromViewRect: CGRect(x: 100, y: 250, width: 100, height: 50),
                                            viewSize: CGSize(width: 1000, height: 500),
                                            imageSize: CGSize(width: 3000, height: 750))
check(nonUniform.origin.x == 300 && nonUniform.width == 300 && nonUniform.height == 75,
      "非等比缩放按轴独立换算")
check(approx(CGFloat(nonUniform.minY), floor((500 - 300) * 1.5), 0.5), "非等比 y 起点正确")

print("== 归一化区域（上次区域）==")
if let n = CoordinateMapper.normalizedRegion(global: CGRect(x: 2400, y: 246, width: 302.4, height: 491),
                                             on: retinaRight) {
    check(approx(n.minX, 480.0 / 1512) && approx(n.width, 302.4 / 1512), "归一化坐标正确")
    let restored = CoordinateMapper.globalRect(
        fromPixel: CGRect(x: n.minX * 3024, y: n.minY * 1964,
                          width: n.width * 3024, height: n.height * 1964),
        geometry: retinaRight
    )
    check(approx(restored.width, 302.4, 0.6) && approx(restored.minX, 2400, 0.6), "同分辨率还原一致")
} else {
    check(false, "归一化应有交集")
}

print("== 视图内 y 翻转 ==")
check(CoordinateMapper.localPoint(fromViewPoint: CGPoint(x: 30, y: 40), viewHeight: 100).y == 60,
      "localPoint y 翻转")

print("== AnnotateKit 撤销/重做栈 ==")
do {
    let engine = UndoEngine()
    check(engine.items.isEmpty && !engine.canUndo && !engine.canRedo, "初始空状态")

    engine.perform(AddAnnotationCommand(Annotation(kind: .arrow, points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5)], colorIndex: 0)))
    engine.perform(AddAnnotationCommand(Annotation(
        kind: .counter, points: [CGPoint(x: 0.2, y: 0.2)], colorIndex: 1,
        counterValue: engine.state.nextCounter)))
    check(engine.state.nextCounter == 2, "数字标注放置后自增")
    check(engine.items.count == 2 && engine.canUndo, "两次添加后可撤销")

    engine.undo()
    check(engine.items.count == 1 && engine.state.nextCounter == 1, "撤销数字标注后计数回退")
    check(engine.canRedo, "撤销后可重做")

    engine.redo()
    // 撤销重做应恢复"原标注"（保留它当初领取的序号 1），nextCounter 延续为 2
    check(engine.items.count == 2 && engine.state.nextCounter == 2 && engine.items.last?.counterValue == 1,
          "重做恢复数字标注且序号延续")

    _ = engine.removeTop()
    check(engine.items.count == 1, "removeTop 删除顶层")
    engine.undo()
    check(engine.items.count == 2, "删除可被撤销")

    // 栈深上限
    let e2 = UndoEngine()
    for i in 0..<120 {
        e2.perform(AddAnnotationCommand(Annotation(kind: .rectangle,
                                                   points: [CGPoint(x: CGFloat(i) / 200, y: 0),
                                                            CGPoint(x: 0.9, y: 0.9)],
                                                   colorIndex: 0)))
    }
    var undoCount = 0
    while e2.undo() { undoCount += 1 }
    check(undoCount == 100, "撤销栈上限 100（实际 \(undoCount)）")

    // 渲染冒烟：composite 与 overlay 在给定输入下应产出非 nil 图像
    if let base = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() {
        let mosaic = AnnotationRenderer.pixelated(base)
        check(mosaic != nil, "马赛克底图生成")
        let composed = AnnotationRenderer.composite(base: base,
                                                    annotations: [Annotation(kind: .arrow, points: [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)], colorIndex: 0),
                                                                  Annotation(kind: .mosaic, points: [CGPoint(x: 0, y: 0.5), CGPoint(x: 0.5, y: 0.5)], colorIndex: 1)],
                                                    selectionPointWidth: 100,
                                                    mosaicImage: mosaic)
        check(composed != nil, "合成导出图像")
        let ov = AnnotationRenderer.overlay(annotations: [Annotation(kind: .counter, points: [CGPoint(x: 0.5, y: 0.5)], colorIndex: 2, counterValue: 7)],
                                            size: CGSize(width: 40, height: 30),
                                            selectionPointWidth: 100,
                                            mosaicImage: nil)
        check(ov != nil, "透明叠加层生成")
    }
}

print("== 标注渲染方向基准（NSBitmapImageRep 绝对真值锚点）==")
do {
    // 绝对真值：NSBitmapImageRep.colorAt(x:y:) 的 (0,0) = 图像左上角（AppKit 文档定义），
    // 不经过任何 CGContext，杜绝"位图上下文自指"导致的测试失真。
    final class Probe {
        let rep: NSBitmapImageRep
        let w: Int, h: Int
        init(_ image: CGImage) {
            rep = NSBitmapImageRep(cgImage: image)
            w = rep.pixelsWide; h = rep.pixelsHigh
        }
        func isRed(x: Int, y: Int) -> Bool {
            guard let c = rep.colorAt(x: x, y: y) else { return false }
            return c.redComponent * 255 > 150 && c.greenComponent * 255 < 120
                && c.blueComponent * 255 < 120 && c.alphaComponent > 0.8
        }
        func isDark(x: Int, y: Int) -> Bool {
            guard let c = rep.colorAt(x: x, y: y) else { return false }
            return c.redComponent * 255 < 60 && c.alphaComponent > 0.9
        }
    }

    // 用"原始字节"构造上白下黑的底图（绕开一切 CGContext 语义），
    // 再用 Probe 校准本平台对首行字节的真实解读，后续断言基于校准结果。
    func splitBase(w: Int, h: Int) -> (CGImage, firstRowIsWhite: Bool) {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            let white = y < h / 2 ? UInt8(255) : UInt8(25)
            for x in 0..<w {
                let i = (y * w + x) * 4
                px[i] = white; px[i+1] = white; px[i+2] = white; px[i+3] = 255
            }
        }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let img = ctx.makeImage()!
        let p = Probe(img)
        let firstWhite = !p.isDark(x: w / 2, y: 2)
        return (img, firstWhite)
    }

    func redCounts(_ probe: Probe) -> (top: Int, bottom: Int) {
        var top = 0, bottom = 0
        for y in 0..<probe.h / 2 { for x in 0..<probe.w where probe.isRed(x: x, y: y) { top += 1 } }
        for y in probe.h / 2..<probe.h { for x in 0..<probe.w where probe.isRed(x: x, y: y) { bottom += 1 } }
        return (top, bottom)
    }

    // 红色数字标注 @ 归一化 (0.5, 0.12)：视觉顶部中央（y 向下约定）
    let annTop = Annotation(kind: .counter, points: [CGPoint(x: 0.5, y: 0.12)],
                            colorIndex: 0, counterValue: 1)

    // ── 检查 A：合成导出中，底图方向是否保持 ──
    let (base, firstWhite) = splitBase(w: 100, h: 100)
    if let comp = AnnotationRenderer.composite(base: base, annotations: [annTop],
                                               selectionPointWidth: 100, mosaicImage: nil) {
        let p = Probe(comp)
        // 底图校准：firstRowIsWhite=true ⇒ 底部应为暗色；反之亦然
        let bottomDark = p.isDark(x: p.w / 2, y: p.h - 4)
        let baseOK = firstWhite ? bottomDark : !bottomDark
        check(baseOK, "合成导出：底图方向保持（首行白=\(firstWhite)，底部暗=\(bottomDark)）")
        let rc = redCounts(p)
        check(rc.top > 30 && rc.bottom == 0,
              "合成导出：标注在视觉顶部（上 \(rc.top) / 下 \(rc.bottom)）")
    } else { check(false, "合成导出：生成失败") }

    // ── 检查 B：透明叠加层同样以绝对真值验证 ──
    if let ov = AnnotationRenderer.overlay(annotations: [annTop],
                                           size: CGSize(width: 100, height: 100),
                                           selectionPointWidth: 100, mosaicImage: nil) {
        let p = Probe(ov)
        let rc = redCounts(p)
        check(rc.top > 30 && rc.bottom == 0,
              "叠加层：标注在视觉顶部（上 \(rc.top) / 下 \(rc.bottom)）")
    } else { check(false, "叠加层：生成失败") }

    // ── 检查 C：箭头方向（绝对真值）—— 从左上到右下，头部像素应在右下象限 ──
    let arrow = Annotation(kind: .arrow, points: [CGPoint(x: 0.15, y: 0.15), CGPoint(x: 0.85, y: 0.85)],
                           colorIndex: 0, width: 5)
    if let ov = AnnotationRenderer.overlay(annotations: [arrow],
                                           size: CGSize(width: 120, height: 120),
                                           selectionPointWidth: 120, mosaicImage: nil) {
        let p = Probe(ov)
        var head = 0, tail = 0
        for y in Int(0.72 * Double(p.h))..<p.h { for x in Int(0.72 * Double(p.w))..<p.w where p.isRed(x: x, y: y) { head += 1 } }
        for y in 0..<Int(0.28 * Double(p.h)) { for x in 0..<Int(0.28 * Double(p.w)) where p.isRed(x: x, y: y) { tail += 1 } }
        check(head > tail, "箭头方向：头(右下 \(head)) 应多于尾(左上 \(tail))")
    }
}

print("== 注释气泡渲染（F4-9；2026-08-29 方案④迷你圆头尾）==")
do {
    final class CProbe {
        let rep: NSBitmapImageRep
        init(_ image: CGImage) { rep = NSBitmapImageRep(cgImage: image) }
        func isDark(x: Int, y: Int) -> Bool {
            guard let c = rep.colorAt(x: x, y: y) else { return false }
            return c.redComponent * 255 < 70 && c.alphaComponent > 0.8
        }
        func isRedDot(x: Int, y: Int) -> Bool {
            guard let c = rep.colorAt(x: x, y: y) else { return false }
            return c.redComponent * 255 > 150 && c.greenComponent * 255 < 120
        }
        func isRedText(x: Int, y: Int) -> Bool {
            guard let c = rep.colorAt(x: x, y: y) else { return false }
            return c.redComponent * 255 > 150 && c.greenComponent * 255 < 120
                && c.blueComponent * 255 < 120
        }
    }

    // 与应用同路径：冻结框尺寸 + 方案④尾巴（scale=1，字号 18px）
    let W = 300, H = 200
    let fs = CalloutLayout.fontSize(strokeWidth: 5)
    let boxSize = CalloutLayout.boxSize(text: "AB", fontSize: fs, maxWidth: 200)

    /// 框位按应用规则布置：水平侧框边 = 锚点 ± anchorGap，垂直居中于锚点
    func renderCallout(anchorRaw: CGPoint, side: CalloutLayout.Side) -> (CProbe, CGRect, CGPoint)? {
        let origin: CGPoint
        switch side {
        case .right: origin = CGPoint(x: anchorRaw.x + CalloutLayout.anchorGap,
                                      y: anchorRaw.y + boxSize.height / 2)
        default:     origin = CGPoint(x: anchorRaw.x - CalloutLayout.anchorGap - boxSize.width,
                                      y: anchorRaw.y + boxSize.height / 2)
        }
        let anchorN = CGPoint(x: anchorRaw.x / CGFloat(W), y: anchorRaw.y / CGFloat(H))
        let originN = CGPoint(x: origin.x / CGFloat(W), y: origin.y / CGFloat(H))
        guard let ov = AnnotationRenderer.overlay(
            annotations: [Annotation(kind: .callout, points: [anchorN, originN],
                                     colorIndex: 0, width: 5,
                                     calloutBoxSize: boxSize, text: "AB")],
            size: CGSize(width: W, height: H), selectionPointWidth: CGFloat(W), mosaicImage: nil)
        else { return nil }
        return (CProbe(ov), CGRect(origin: origin, size: boxSize), anchorRaw)
    }

    // 默认：框在锚点右侧，迷你尾从框左边缘指向红点
    if let (p, box, anchor) = renderCallout(anchorRaw: CGPoint(x: 60, y: 100), side: .right) {
        let mid = CGPoint(x: box.midX, y: box.midY)
        check(box.minX > anchor.x && p.isDark(x: Int(mid.x), y: Int(mid.y)), "默认框在锚点右侧且框体深色")
        var red = 0
        for y in Int(box.minY)..<Int(box.maxY) { for x in Int(box.minX)..<Int(box.maxX) where p.isRedText(x: x, y: y) { red += 1 } }
        check(red > 8, "框内色板色文字像素 \(red) > 8（文字跟色板）")
        // 尾巴可见段：框边 → 尖端（tip = 框边向红点方向 tailProtrude）
        let attach = CalloutLayout.tailAttach(dot: anchor, boxRect: box)
        let swoosh = CalloutLayout.tailSwoosh(attach: attach, dot: anchor)
        let tipX = Int((swoosh.tip.x + box.minX) / 2)
        check(p.isDark(x: tipX, y: Int(attach.y)), "迷你尾从框边指向红点（可见段深色）")
        check(swoosh.tip.x > anchor.x, "尾巴尖端在红点与框边之间（不越过红点）")
        check(p.isRedDot(x: Int(anchor.x), y: Int(anchor.y)), "锚点为色板色圆点")
    } else { check(false, "注释渲染（默认）生成失败") }

    // 翻转：框在锚点左侧，尾从框右边缘指向红点
    if let (p, box, anchor) = renderCallout(anchorRaw: CGPoint(x: 240, y: 100), side: .left) {
        check(box.maxX < anchor.x && p.isDark(x: Int(box.midX), y: Int(box.midY)), "翻转框在锚点左侧")
        let attach = CalloutLayout.tailAttach(dot: anchor, boxRect: box)
        let swoosh = CalloutLayout.tailSwoosh(attach: attach, dot: anchor)
        let tipX = Int((swoosh.tip.x + box.maxX) / 2)
        check(p.isDark(x: tipX, y: Int(attach.y)), "翻转尾巴在框右侧（可见段深色）")
        check(swoosh.tip.x < anchor.x, "翻转尾巴尖端不越过红点")
        check(p.isRedDot(x: Int(anchor.x), y: Int(anchor.y)), "翻转形态锚点色点完好")
    } else { check(false, "注释渲染（翻转）生成失败") }

    // 垂直方位（纯几何）：红点在框正下方 → 吸附底边、尖端指向下方
    do {
        let boxRect = CGRect(x: 100, y: 100, width: 50, height: 30)   // y-up：底边 y=100
        let dot = CGPoint(x: 125, y: 80)
        let attach = CalloutLayout.tailAttach(dot: dot, boxRect: boxRect)
        check(abs(attach.x - 125) < 0.01 && abs(attach.y - 100) < 0.01, "垂直分支：吸附点落在框底边")
        let swoosh = CalloutLayout.tailSwoosh(attach: attach, dot: dot)
        check(abs(swoosh.base1.y - 102) < 0.01 && abs(swoosh.base2.y - 102) < 0.01,
              "垂直分支：尾底边塞进框内 2pt（遮缝）")
        check(swoosh.tip.y < 100 && swoosh.tip.y > dot.y, "垂直分支：尖端指向下方红点")
    }

    // 红点半径封顶（约句号大小）：默认小点、极大字号仍封顶
    check(CalloutLayout.dotRadius(fontSize: CalloutLayout.fontSize(strokeWidth: 5)) < 3,
          "默认字号红点为小点（半径 < 3pt）")
    check(CalloutLayout.dotRadius(fontSize: 999) == 3.5, "红点半径封顶 3.5pt")
}

// F-4：HistoryStore 存取 + 损坏容灾用例块已随截图历史归档功能整删

print("== WindowScanner 实机扫描（探针）==")
do {
    let wins = WindowScanner.scan(excludingPID: ProcessInfo.processInfo.processIdentifier)
    print("   扫描到 \(wins.count) 个窗口")
    for w in wins.prefix(6) { print("   - \(w.ownerName) \(Int(w.rect.width))x\(Int(w.rect.height))") }
    check(true, "实机扫描执行")
}

print("== WindowScanner 坐标换算 ==")
do {
    // 换算基准=主屏高度（与外接屏无关）；屏布局仅用于文档化场景
    // 布局示例：主屏 {0,0,1440,900} + 外接屏 {1440,-250,1920,1080}（底对齐，不高于主屏顶）
    // CG 顶部原点 {1500,100,400,300} → 底部原点 y = primaryH(900) - maxY(400) = 500
    let r = WindowScanner.appKitRect(fromCGBounds: CGRect(x: 1500, y: 100, width: 400, height: 300),
                                     primaryHeight: 900)
    check(r == CGRect(x: 1500, y: 500, width: 400, height: 300), "CG→AppKit 换算")
    check(WindowScanner.appKitRect(fromCGBounds: CGRect(x: 0, y: 0, width: 0, height: 5),
                                   primaryHeight: 900) == nil, "零宽窗口过滤")
    // 主屏窗口：cgY=0 → 贴主屏顶
    let r2 = WindowScanner.appKitRect(fromCGBounds: CGRect(x: 10, y: 0, width: 800, height: 600),
                                      primaryHeight: 900)
    check(r2?.minY == 300, "贴顶窗口换算（y=\(r2?.minY ?? -1)）")

    // 回归（2026-08-23 外接显示器选区错乱 bug）：外接屏顶边高于主屏顶边时，
    // 旧算法 max(各屏 maxY) 会把所有窗口矩形整体上移「超出量」（实测 +410pt）。
    // 实机布局：主屏 {0,0,1710,1112} @2x + 外接屏 {1710,442,1920,1080} @1x。
    let r3 = WindowScanner.appKitRect(fromCGBounds: CGRect(x: 147, y: 59, width: 1286, height: 1048),
                                      primaryHeight: 1112)
    check(r3?.minY == 5, "外接屏高于主屏·主屏窗口换算（y=\(r3?.minY ?? -1)，旧算法得 415）")
    let r4 = WindowScanner.appKitRect(fromCGBounds: CGRect(x: 1710, y: -380, width: 1920, height: 1050),
                                      primaryHeight: 1112)
    check(r4?.minY == 442, "外接屏高于主屏·外接屏窗口换算（y=\(r4?.minY ?? -1)，旧算法得 852）")

    // HotkeyCombo Codable 往返
    let combo = HotkeyCombo(keyCode: 0x00, modifiers: HotkeyCombo.control | HotkeyCombo.option)
    let data = try JSONEncoder().encode(combo)
    let back = try JSONDecoder().decode(HotkeyCombo.self, from: data)
    check(back == combo, "热键组合 Codable 往返")
}

print("== 橡皮擦·时序栈（只擦它之前的内容，擦后新标注不受影响）==")
temporalStack: do {
    let W = 400, H = 300
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    let base = ctx.makeImage()!
    func rgb(_ img: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
        let rep = NSBitmapImageRep(cgImage: img)
        guard let c = rep.colorAt(x: x, y: y) else { return (-1, -1, -1) }
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
    // 栈序：蓝箭头(横贯) → 橡皮擦竖带(中央) → 绿箭头(短，横跨洞区)
    let blueArrow = Annotation(kind: .arrow, points: [CGPoint(x: 0.15, y: 0.5), CGPoint(x: 0.85, y: 0.5)],
                               colorIndex: 1, width: 5)
    let eraser = Annotation(kind: .eraser, points: [CGPoint(x: 0.5, y: 0.2), CGPoint(x: 0.5, y: 0.8)],
                            colorIndex: 0, width: 5)
    let greenArrow = Annotation(kind: .arrow, points: [CGPoint(x: 0.46, y: 0.5), CGPoint(x: 0.54, y: 0.5)],
                                colorIndex: 2, width: 5)
    guard let out = AnnotationRenderer.composite(base: base,
                                                 annotations: [blueArrow, eraser, greenArrow],
                                                 selectionPointWidth: CGFloat(W), mosaicImage: nil) else {
        check(false, "时序栈：合成失败"); break temporalStack
    }
    func isRed(_ c: (Int, Int, Int)) -> Bool { c.0 > 170 && c.1 < 90 && c.2 < 90 }
    func isBlue(_ c: (Int, Int, Int)) -> Bool { c.2 > 200 && c.0 < 90 }
    func isGreen(_ c: (Int, Int, Int)) -> Bool { c.1 > 170 && c.0 < 130 && c.2 < 120 }
    // 洞内中线：绿箭头画在橡皮擦之后 → 完整可见（此前 bug 会把它抠掉）
    check(isGreen(rgb(out, 200, 150)), "时序：擦除后的新标注浮在洞上 (\(rgb(out, 200, 150)))")
    // 洞内非箭杆处：仍是被擦出的底图红（洞没有消失）
    check(isRed(rgb(out, 200, 100)), "时序：洞仍然存在 (\(rgb(out, 200, 100)))")
    // 擦除未及处：蓝箭头原样保留
    check(isBlue(rgb(out, 100, 150)), "时序：先于擦除的蓝箭完好 (\(rgb(out, 100, 150)))")

    // ReplaceAnnotationCommand 撤销/重做往返（几何编辑收笔的落栈通道）
    let eng = UndoEngine()
    let original = Annotation(kind: .rectangle, points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.4, y: 0.4)],
                              colorIndex: 0)
    eng.perform(AddAnnotationCommand(original))
    let moved = Annotation(kind: .rectangle, points: [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.6, y: 0.6)],
                           colorIndex: 0)
    eng.perform(ReplaceAnnotationCommand(old: original, new: moved))
    check(eng.items.first?.points == moved.points, "替换命令生效")
    eng.undo()
    check(eng.items.first?.points == original.points, "撤销还原旧几何")
    eng.redo()
    check(eng.items.first?.points == moved.points, "重做应用新几何")
}

print("== 橡皮擦·像素语义（标注层=一张画布，destinationOut 抠洞）==")
do {
    // 绝对真值：NSBitmapImageRep.colorAt((0,0)=图像左上)。所有图案仅沿 x 变化、
    // 断言取画面中线 → 与位图行序无关。画布 400×300，selectionPointWidth=400（scale=1）。
    func rawImage(w: Int, h: Int, pixel: (Int) -> (UInt8, UInt8, UInt8)) -> CGImage {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = pixel(x); let i = (y * w + x) * 4
            px[i] = c.0; px[i+1] = c.1; px[i+2] = c.2; px[i+3] = 255
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }
    func rgb(_ img: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
        let rep = NSBitmapImageRep(cgImage: img)
        guard let c = rep.colorAt(x: x, y: y) else { return (-1, -1, -1) }
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
    let isRed   = { (c: (Int, Int, Int)) in c.0 > 170 && c.1 < 90 && c.2 < 90 }       // 底图纯红
    let isBlue  = { (c: (Int, Int, Int)) in c.2 > 200 && c.0 < 90 }                   // 调色板蓝
    let isGreen = { (c: (Int, Int, Int)) in c.1 > 170 && c.0 < 130 && c.2 < 120 }     // 调色板绿
    let W = 400, H = 300

    eraserCaseA: do {
    // 用例 A｜画笔擦除箭头中段：擦过处露底图，其余像素（含箭头部）一个不动，绝不拆段
        let base = rawImage(w: W, h: H) { _ in (255, 0, 0) }
        let arrow = Annotation(kind: .arrow, points: [CGPoint(x: 0.15, y: 0.5), CGPoint(x: 0.85, y: 0.5)],
                               colorIndex: 1, width: 5)
        let eraser = Annotation(kind: .eraser, points: [CGPoint(x: 0.5, y: 0.2), CGPoint(x: 0.5, y: 0.8)],
                                colorIndex: 0, width: 5)
        guard let out = AnnotationRenderer.composite(base: base, annotations: [arrow, eraser],
                                                     selectionPointWidth: CGFloat(W), mosaicImage: nil) else {
            check(false, "A: 合成失败"); break eraserCaseA
        }
        check(isRed(rgb(out, 200, 150)), "A: 轨迹经过处露出底图 (\(rgb(out, 200, 150)))")
        check(isBlue(rgb(out, 100, 150)), "A: 左侧箭头完好 (\(rgb(out, 100, 150)))")
        check(isBlue(rgb(out, 330, 150)), "A: 箭头三角头部完好（不拆段） (\(rgb(out, 330, 150)))")

        // 撤销一整笔 → 像素完整恢复（笔画是命令，不破坏原标注数据）
        let eng = UndoEngine()
        eng.perform(AddAnnotationCommand(arrow))
        eng.perform(AddAnnotationCommand(eraser))
        eng.undo()
        if let restored = AnnotationRenderer.composite(base: base, annotations: eng.items,
                                                       selectionPointWidth: CGFloat(W), mosaicImage: nil) {
            check(isBlue(rgb(restored, 200, 150)), "A: 撤销整笔后中段恢复")
        }
    }

    eraserCaseB: do {
    // 用例 B｜框选擦除：矩形内全擦、矩形外不动
        let base = rawImage(w: W, h: H) { _ in (255, 0, 0) }
        let arrow = Annotation(kind: .arrow, points: [CGPoint(x: 0.15, y: 0.5), CGPoint(x: 0.85, y: 0.5)],
                               colorIndex: 1, width: 5)
        let eraser = Annotation(kind: .eraser, points: [CGPoint(x: 0.55, y: 0.2), CGPoint(x: 0.9, y: 0.8)],
                                colorIndex: 0, width: 5, eraserRect: true)
        guard let out = AnnotationRenderer.composite(base: base, annotations: [arrow, eraser],
                                                     selectionPointWidth: CGFloat(W), mosaicImage: nil) else {
            check(false, "B: 合成失败"); break eraserCaseB
        }
        check(isRed(rgb(out, 300, 150)), "B: 框内箭头像素被擦除 (\(rgb(out, 300, 150)))")
        check(isBlue(rgb(out, 100, 150)), "B: 框外左侧完好 (\(rgb(out, 100, 150)))")
        check(isBlue(rgb(out, 214, 150)), "B: 框左边界外像素未误伤 (\(rgb(out, 214, 150)))")
    }

    eraserCaseC: do {
    // 用例 C｜马赛克擦除：洞内逐像素露出原图（黑白条纹可判定），洞外仍是像素化灰
        let base = rawImage(w: W, h: H) { x in (x / 4) % 2 == 0 ? (18, 18, 18) : (237, 237, 237) }
        let mosaicImg = AnnotationRenderer.pixelated(base)
        let mosaic = Annotation(kind: .mosaic, points: [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)],
                                colorIndex: 0, mosaicRect: true)
        let eraser = Annotation(kind: .eraser, points: [CGPoint(x: 0.5, y: 0.5)],
                                colorIndex: 0, width: 5)
        guard let mosaicOnly = AnnotationRenderer.composite(base: base, annotations: [mosaic],
                                                            selectionPointWidth: CGFloat(W), mosaicImage: mosaicImg),
              let out = AnnotationRenderer.composite(base: base, annotations: [mosaic, eraser],
                                                     selectionPointWidth: CGFloat(W), mosaicImage: mosaicImg) else {
            check(false, "C: 合成失败"); break eraserCaseC
        }
        func near(_ c: (Int, Int, Int), _ v: Int, _ tol: Int) -> Bool {
            abs(c.0 - v) <= tol && abs(c.1 - v) <= tol && abs(c.2 - v) <= tol
        }
        let c198 = rgb(out, 198, 150), c202 = rgb(out, 202, 150)
        check(near(c198, 237, 4), "C: 洞内亮条纹原图重现 (\(c198))")
        check(near(c202, 18, 4), "C: 洞内暗条纹原图重现——逐像素级 (\(c202))")
        // 洞外不变量：与"纯马赛克（无橡皮）"输出逐位一致——轨迹未经过的像素一个不动
        // （不假设像素化块的具体灰度值，只验证"未被触碰"这一语义本身）
        let outside = [(160, 100), (260, 200), (30, 250), (385, 40)]
        let untouched = outside.allSatisfy { rgb(out, $0.0, $0.1) == rgb(mosaicOnly, $0.0, $0.1) }
        check(untouched, "C: 洞外采样点与纯马赛克输出逐位一致（无误擦）")
        check(!near(rgb(mosaicOnly, 198, 150), 237, 4), "C: 对照组——无橡皮时该点非原条纹值")
    }

    eraserCaseD: do {
    // 用例 D｜数字标注同逻辑：圆被横笔穿过 → 经过处擦除，其余保留
        let base = rawImage(w: W, h: H) { _ in (255, 0, 0) }
        let counter = Annotation(kind: .counter, points: [CGPoint(x: 0.5, y: 0.5)],
                                 colorIndex: 2, counterValue: 1)
        let eraser = Annotation(kind: .eraser, points: [CGPoint(x: 0.3, y: 0.5), CGPoint(x: 0.49, y: 0.5)],
                                colorIndex: 0, width: 5)
        guard let out = AnnotationRenderer.composite(base: base, annotations: [counter, eraser],
                                                     selectionPointWidth: CGFloat(W), mosaicImage: nil) else {
            check(false, "D: 合成失败"); break eraserCaseD
        }
        check(isRed(rgb(out, 195, 150)), "D: 圆内轨迹经过处擦除 (\(rgb(out, 195, 150)))")
        check(isGreen(rgb(out, 208, 150)), "D: 圆右侧未经过处完好 (\(rgb(out, 208, 150)))")
        check(isRed(rgb(out, 160, 150)), "D: 圆外原本就是底图 (\(rgb(out, 160, 150)))")
    }
}

print("== 数字标注·回收复用（删除补号，2026-08-24 用户裁定）==")
do {
    let engine = UndoEngine()
    for v in 1...5 {
        engine.perform(AddAnnotationCommand(Annotation(
            kind: .counter, points: [CGPoint(x: 0.1 * CGFloat(v), y: 0.5)],
            colorIndex: 0, counterValue: v)))
    }
    check(engine.state.nextGapCounter == 6, "满编 1..5 后下一号为 6")
    if let three = engine.items.first(where: { $0.counterValue == 3 }) {
        engine.perform(RemoveAnnotationCommand(three))
    }
    check(engine.state.nextGapCounter == 3, "删除 3 后下一号回收为 3")
    engine.perform(AddAnnotationCommand(Annotation(
        kind: .counter, points: [CGPoint(x: 0.9, y: 0.5)], colorIndex: 0,
        counterValue: engine.state.nextGapCounter)))
    check(engine.state.nextGapCounter == 6, "补 3 后继续标注为 6")
    check(engine.items.compactMap(\.counterValue).sorted() == [1, 2, 3, 4, 5],
          "回收后序列 1..5 无重复无空洞（既有项不改号）")
}

print("== 批量替换命令·选区调整撤销往返 ==")
do {
    let engine = UndoEngine()
    let old = NSRect(x: 100, y: 100, width: 200, height: 100)
    let new = NSRect(x: 150, y: 80, width: 400, height: 200)
    func remap(_ items: [Annotation]) -> [Annotation] {
        items.map { item in
            var it = item
            it.points = item.points.map { p in
                CGPoint(x: ((old.minX + p.x * old.width) - new.minX) / new.width,
                        y: ((old.minY + p.y * old.height) - new.minY) / new.height)
            }
            return it
        }
    }
    let snapshot = [Annotation(kind: .arrow,
                               points: [CGPoint(x: 0.25, y: 0.5), CGPoint(x: 0.75, y: 0.5)],
                               colorIndex: 0)]
    engine.perform(AddAnnotationCommand(snapshot[0]))
    engine.perform(ReplaceAllItemsCommand(old: snapshot, new: remap(snapshot)))
    check(approx(engine.items[0].points[0].x, 0.0) && approx(engine.items[0].points[0].y, 0.35),
          "重映射坐标正确（内容钉在冻结帧像素上）")
    check(engine.items[0].id == snapshot[0].id, "批量替换保持元素身份")
    engine.undo()
    check(engine.items[0].points == snapshot[0].points, "撤销还原原几何")
    engine.redo()
    check(approx(engine.items[0].points[0].x, 0.0) && approx(engine.items[0].points[0].y, 0.35)
          && engine.items[0].id == snapshot[0].id, "重做应用新几何且身份不变")
}

// MARK: - F4-12 直线/椭圆形态渲染（Kit 层像素回归）

do {
    // 100×80 纯白底图
    func solidWhite(w: Int, h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }
    func pixels(_ img: CGImage?) -> [UInt8] {
        guard let img else { return [] }
        var data = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let ctx = CGContext(data: &data, width: img.width, height: img.height,
                            bitsPerComponent: 8, bytesPerRow: img.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.interpolationQuality = .none
        ctx?.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return data
    }
    let base = solidWhite(w: 100, h: 80)
    let pts = [CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.8, y: 0.5)]

    let withHead = pixels(AnnotationRenderer.composite(
        base: base, annotations: [Annotation(kind: .arrow, points: pts, colorIndex: 0, width: 6)],
        selectionPointWidth: 100, mosaicImage: nil))
    let asLine = pixels(AnnotationRenderer.composite(
        base: base, annotations: [Annotation(kind: .arrow, points: pts, colorIndex: 0, width: 6,
                                             arrowAsLine: true)],
        selectionPointWidth: 100, mosaicImage: nil))
    check(withHead != asLine, "直线与箭头渲染位级不同（三角头被去除）")

    // 直线中段应有红色（颜色索引 0）
    if asLine.count == 100 * 80 * 4 {
        let mid = (40 * 100 + 50) * 4   // 归一化 y=0.5 → 位图 y=40（y 向上）
        let isRedMid = asLine[mid] > 200 && asLine[mid + 1] < 90 && asLine[mid + 2] < 90
        check(isRedMid, "直线中段着色正确")
    } else {
        check(false, "直线合成输出尺寸正确")
    }

    // 椭圆：环着色、中心留白
    let ell = pixels(AnnotationRenderer.composite(
        base: base,
        annotations: [Annotation(kind: .rectangle,
                                 points: [CGPoint(x: 0.2, y: 0.25), CGPoint(x: 0.8, y: 0.75)],
                                 colorIndex: 0, width: 4, rectAsEllipse: true)],
        selectionPointWidth: 100, mosaicImage: nil))
    if ell.count == 100 * 80 * 4 {
        func rgb(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let i = (y * 100 + x) * 4
            return (ell[i], ell[i + 1], ell[i + 2])
        }
        let center = rgb(50, 40)          // 椭圆中心（归一化 0.5,0.5）
        check(center.0 > 230 && center.1 > 230 && center.2 > 230, "椭圆中心未填充（留白）")
        let leftEdge = rgb(20, 40)        // 左顶点（归一化 x=0.2）
        check(leftEdge.0 > 180 && leftEdge.1 < 120, "椭圆左缘描边着色")
        // 对照组：同参数方框与椭圆位级不同（角点差异）
        let rectImg = pixels(AnnotationRenderer.composite(
            base: base,
            annotations: [Annotation(kind: .rectangle,
                                     points: [CGPoint(x: 0.2, y: 0.25), CGPoint(x: 0.8, y: 0.75)],
                                     colorIndex: 0, width: 4)],
            selectionPointWidth: 100, mosaicImage: nil))
        check(rectImg != ell, "椭圆与方框渲染位级不同")
    } else {
        check(false, "椭圆合成输出尺寸正确")
    }
}

print("== 2026-12-07 截图优化回归（Callout 方位 / 短箭头）==")
do {
    // 1) derivedSide 在 y-up 坐标系下框在锚点上方应判定为 .top（旧实现误返 .bottom）
    let anchor = CGPoint(x: 100, y: 100)
    let boxAbove = CGRect(x: 70, y: 120, width: 60, height: 30)
    let boxBelow = CGRect(x: 70, y: 50, width: 60, height: 30)
    let boxLeft  = CGRect(x: 20, y: 85, width: 60, height: 30)
    let boxRight = CGRect(x: 120, y: 85, width: 60, height: 30)
    check(CalloutLayout.derivedSide(anchor: anchor, boxRect: boxAbove, isYUp: true) == .top,
          "y-up 框在锚点上方判定为 .top")
    check(CalloutLayout.derivedSide(anchor: anchor, boxRect: boxBelow, isYUp: true) == .bottom,
          "y-up 框在锚点下方判定为 .bottom")
    check(CalloutLayout.derivedSide(anchor: anchor, boxRect: boxLeft, isYUp: true) == .left,
          "y-up 框在锚点左侧判定为 .left")
    check(CalloutLayout.derivedSide(anchor: anchor, boxRect: boxRight, isYUp: true) == .right,
          "y-up 框在锚点右侧判定为 .right")

    // 2) 短箭头不向尾部反穿：在 (0.5, 0.5) → (0.54, 0.5) 极短箭头左侧不应出现杆尾像素
    let w = 100, h = 100
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let whiteBase = ctx.makeImage()!
    if let shortImg = AnnotationRenderer.composite(
        base: whiteBase,
        annotations: [Annotation(kind: .arrow,
                                 points: [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.54, y: 0.5)],
                                 colorIndex: 0, width: 10)],
        selectionPointWidth: CGFloat(w), mosaicImage: nil) {
        let rep = NSBitmapImageRep(cgImage: shortImg)
        let tailBehind = rep.colorAt(x: 35, y: 50)
        check((tailBehind?.redComponent ?? 0) > 0.9 && (tailBehind?.greenComponent ?? 0) > 0.9,
              "短箭头杆尾不反向穿出三角底边")
    } else {
        check(false, "短箭头渲染合成成功")
    }

    // 3) 三种高级马赛克风格（像素格 / 毛玻璃 / 晶格体）均产出有效图像且互不相同
    var mosaicTestBasePx = [UInt8](repeating: 0, count: 80 * 80 * 4)
    for y in 0..<80 {
        for x in 0..<80 {
            let i = (y * 80 + x) * 4
            mosaicTestBasePx[i] = UInt8((x * 3) % 255)
            mosaicTestBasePx[i + 1] = UInt8((y * 3) % 255)
            mosaicTestBasePx[i + 2] = UInt8(((x + y) * 2) % 255)
            mosaicTestBasePx[i + 3] = 255
        }
    }
    let mCtx = CGContext(data: &mosaicTestBasePx, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 80 * 4,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let mBase = mCtx.makeImage()!
    let pxImg = AnnotationRenderer.styledMosaic(mBase, style: .pixel)
    let blurImg = AnnotationRenderer.styledMosaic(mBase, style: .blur)
    let cryImg = AnnotationRenderer.styledMosaic(mBase, style: .crystal)
    check(pxImg != nil && blurImg != nil && cryImg != nil, "三种马赛克样式均可正常生成")
    if let p = pxImg, let b = blurImg, let c = cryImg {
        let pRep = NSBitmapImageRep(cgImage: p), bRep = NSBitmapImageRep(cgImage: b), cRep = NSBitmapImageRep(cgImage: c)
        check(pRep.tiffRepresentation != bRep.tiffRepresentation && bRep.tiffRepresentation != cRep.tiffRepresentation,
              "三种马赛克样式渲染输出互不相同")
    }
}

print("\n结果: 通过 \(passed)，失败 \(failures.count)")
if !failures.isEmpty {
    print("失败用例:")
    for f in failures { print("  - \(f)") }
    exit(1)
}
print("✅ SelfTest 全部通过")
