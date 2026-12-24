// Copyright 2026 Toolbox. All rights reserved.
//
// LongScreenshotPolicyTests.swift
// 纯手动长截图核心策略门禁测试（v4：ScrollSnap 同源 1:1 垂直原高 + 3 列权重 + 截尾平均）。

import CoreGraphics
import Foundation

@main
struct LongScreenshotPolicyTests {
    private static var passed = 0

    static func main() {
        testNoMovement()
        testNormalScrollDownExactPixel()
        testStickyHeaderAndFooterWithWatermark()
        testWideWhiteMarginDocument()
        testIgnoreRightScrollbar()
        testScrolledUpExactNegative()
        testFastScrollWithSmallOverlap()
        testCompletelyUnrelatedReturnsNil()
        testDisplayLocalSourceRectConversion()
        testEditorAndPinGeometry()
        print("✅ LongScreenshotPolicyTests passed (\(passed) assertions)")
    }

    private static func expect(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("❌ FAILED: \(msg)\n", stderr)
            exit(1)
        }
        passed += 1
    }

    private static func makeDocRows(totalRows: Int, width: Int) -> [[UInt8]] {
        var rows: [[UInt8]] = []
        rows.reserveCapacity(totalRows)
        for r in 0..<totalRows {
            var line = [UInt8](repeating: 248, count: width)
            let isGap = (r % 24 >= 18)
            if !isGap {
                let start = 5 + (r * 7) % max(1, width - 34)
                let len = 10 + (r * 13) % 24
                let fg: UInt8 = (r % 12 == 0) ? 25 : UInt8(40 + (r * 19) % 80)
                for x in start..<min(width - 4, start + len) {
                    if (x + r) % 3 != 0 || r % 12 == 0 {
                        line[x] = fg
                    }
                }
            }
            if r % 36 == 0 {
                for x in 4..<(width - 4) { line[x] = 150 }
            }
            rows.append(line)
        }
        return rows
    }

    private static func makeFrame(_ rows: [[UInt8]]) -> LongScreenshotColumnFrame {
        let h = rows.count
        let w = rows.first?.count ?? 0
        var px: [UInt8] = []
        px.reserveCapacity(w * h)
        for r in rows { px.append(contentsOf: r) }
        guard let f = LongScreenshotColumnFrame(width: w, height: h, pixels: px) else {
            fputs("❌ FAILED: 无法构建采样帧\n", stderr)
            exit(1)
        }
        return f
    }

    private static func testNoMovement() {
        let doc = makeDocRows(totalRows: 260, width: 96)
        let f = makeFrame(Array(doc[0..<180]))
        let match = ScrollSnapOffsetMatcher.estimateOffset(current: f, previous: f)
        expect(match?.offsetPx == 0, "相同两帧必须返回 0，实际：\(String(describing: match))")
    }

    private static func testNormalScrollDownExactPixel() {
        let doc = makeDocRows(totalRows: 400, width: 96)
        let prev = makeFrame(Array(doc[0..<200]))
        let curr = makeFrame(Array(doc[73..<273])) // 精确奇数像素位移 73px
        let match = ScrollSnapOffsetMatcher.estimateOffset(current: curr, previous: prev)
        expect(match?.offsetPx == 73, "1:1 垂直高度必须精确匹配到 73px，实际：\(String(describing: match))")
    }

    private static func testStickyHeaderAndFooterWithWatermark() {
        // 模拟企业微信：顶部固定群标题栏(20px) + 底部固定输入框(18px) + 满屏斜向浅灰水印
        let doc = makeDocRows(totalRows: 500, width: 96)
        var header: [[UInt8]] = []
        for r in 0..<20 {
            var row = [UInt8](repeating: 242, count: 96)
            for x in 8..<46 where (x + r) % 2 == 0 { row[x] = 40 }
            header.append(row)
        }
        var footer: [[UInt8]] = []
        for r in 0..<18 {
            var row = [UInt8](repeating: 238, count: 96)
            for x in 10..<80 where (x + r * 3) % 4 == 0 { row[x] = 60 }
            footer.append(row)
        }

        func addWatermark(_ rows: [[UInt8]]) -> [[UInt8]] {
            var out = rows
            for y in 0..<out.count {
                for x in 0..<out[y].count {
                    // 固定位置的斜向淡灰水印
                    if (x + y) % 29 == 0 && out[y][x] > 200 {
                        out[y][x] = 218
                    }
                }
            }
            return out
        }

        let dynH = 182 // 20 + 182 + 18 = 220
        let prev = makeFrame(addWatermark(header + Array(doc[0..<dynH]) + footer))
        let curr = makeFrame(addWatermark(header + Array(doc[64..<(64 + dynH)]) + footer))

        let match = ScrollSnapOffsetMatcher.estimateOffset(current: curr, previous: prev)
        expect(match?.offsetPx == 64, "含粘性顶底栏+斜向水印应精确匹配 64px，实际：\(String(describing: match))")
    }

    private static func testWideWhiteMarginDocument() {
        var rows: [[UInt8]] = []
        for r in 0..<360 {
            var line = [UInt8](repeating: 255, count: 96)
            if r % 6 < 4 {
                // 只有中间一列有文字（非周期伪随机纹理），左右各 1/3 纯白留白
                let h = (r &* 2654435761) & 0x7fffffff
                let start = 34 + (h % 12)
                let len = 8 + ((h >> 5) % 16)
                for x in start..<min(62, start + len) {
                    line[x] = UInt8(30 + ((h &+ x &* 37) % 110))
                }
            }
            rows.append(line)
        }
        let prev = makeFrame(Array(rows[0..<200]))
        let curr = makeFrame(Array(rows[81..<281]))
        let match = ScrollSnapOffsetMatcher.estimateOffset(current: curr, previous: prev)
        expect(match?.offsetPx == 81, "左右大留白网页应精确匹配 81px，实际：\(String(describing: match))")
    }

    private static func testIgnoreRightScrollbar() {
        let doc = makeDocRows(totalRows: 400, width: 96)
        var r1 = Array(doc[0..<200])
        var r2 = Array(doc[55..<255])
        // 最右 2px 滚动条位置巨变
        for y in 10..<60 { r1[y][94] = 10; r1[y][95] = 10 }
        for y in 110..<160 { r2[y][94] = 10; r2[y][95] = 10 }
        let match = ScrollSnapOffsetMatcher.estimateOffset(current: makeFrame(r2), previous: makeFrame(r1))
        expect(match?.offsetPx == 55, "右侧滚动条变动不应干扰匹配，实际：\(String(describing: match))")
    }

    private static func testScrolledUpExactNegative() {
        let doc = makeDocRows(totalRows: 400, width: 96)
        let prev = makeFrame(Array(doc[100..<300]))
        let curr = makeFrame(Array(doc[42..<242]))
        let match = ScrollSnapOffsetMatcher.estimateOffset(current: curr, previous: prev)
        expect(match?.offsetPx == -58, "向上回滚 58px 应返回 -58，实际：\(String(describing: match))")
    }

    private static func testFastScrollWithSmallOverlap() {
        let doc = makeDocRows(totalRows: 500, width: 96)
        let prev = makeFrame(Array(doc[0..<200]))
        let curr = makeFrame(Array(doc[150..<350])) // 下滚 75%，只剩 25% 重叠
        let match = ScrollSnapOffsetMatcher.estimateOffset(current: curr, previous: prev)
        expect(match?.offsetPx == 150, "75% 大幅快速滚动应精确匹配 150px，实际：\(String(describing: match))")
    }

    private static func testCompletelyUnrelatedReturnsNil() {
        let docA = makeDocRows(totalRows: 220, width: 96)
        // 生成另一份完全不同模式的文档
        var docB: [[UInt8]] = []
        for r in 0..<220 {
            var line = [UInt8](repeating: 30, count: 96)
            for x in 0..<96 where (x + r * 5) % 7 == 0 { line[x] = 230 }
            docB.append(line)
        }
        let match = ScrollSnapOffsetMatcher.estimateOffset(
            current: makeFrame(Array(docB[0..<200])),
            previous: makeFrame(Array(docA[0..<200]))
        )
        expect(match == nil, "完全不相关的画面应返回 nil，实际：\(String(describing: match))")
    }

    private static func testDisplayLocalSourceRectConversion() {
        let displayFrame = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let sel = CGRect(x: -1820, y: 780, width: 400, height: 200)
        let local = LongScreenshotPolicy.displayLocalSourceRect(globalRect: sel, displayFrame: displayFrame)
        expect(abs(local.minX - 100) < 0.01 && abs(local.minY - 100) < 0.01, "副屏坐标转换错误")
        expect(abs(local.width - 400) < 0.01 && abs(local.height - 200) < 0.01, "宽高应不变")
    }

    private static func testEditorAndPinGeometry() {
        let sf = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let tallImg = CGSize(width: 600, height: 4800)

        let fit = LongScreenshotPolicy.editorFitCanvasRect(imagePointSize: tallImg, screenVisibleFrame: sf)
        expect(fit.height <= sf.height - 54 - 86 + 0.5, "适应全图高度必须落在安全区内")
        expect(fit.width < fit.height, "适应全图应保持竖长比例")

        let scroll = LongScreenshotPolicy.editorScrollViewportRect(imagePointSize: tallImg, screenVisibleFrame: sf)
        expect(abs(scroll.width - 600) <= 1, "原宽滚动应尽量保持原宽 600pt")

        let pin = LongScreenshotPolicy.pinInitialRect(imagePointSize: tallImg, screenVisibleFrame: sf)
        expect(pin.height <= sf.height * 0.80 + 1, "贴图初始高度应钳制在屏幕 80% 以内")

        let rightEdgeSel = CGRect(x: 1300, y: 200, width: 130, height: 400)
        let preview = LongScreenshotPolicy.previewPanelFrame(selectionGlobalRect: rightEdgeSel, screenVisibleFrame: sf)
        expect(preview.maxX <= rightEdgeSel.minX, "右侧放不下时预览窗应自动翻到选区左侧")
    }
}
