// Copyright 2026 Toolbox. All rights reserved.
//
// LongScreenshotPolicy.swift
// 纯手动长截图（滚动截图）核心纯逻辑策略（v4：对齐 Brkgng/ScrollSnap 实战最优架构）：
// - 1:1 垂直原高 × ≤96 宽灰度采样（彻底消除垂直压缩量化误差，命中即 ±0px）
// - 左 / 中 / 右 3 列独立权重投票 + 自动避开边缘滚动条
// - 截尾平均（Trimmed Mean）：排序后丢弃误差最大的前 1/3 行，天然免疫粘性顶/底栏、斜向水印与动态光标
// - 粗搜候选（+ Vision 提议 ±2px 双向验证）→ 3 列 1:1 像素精验（含 ±1px 亚像素抗锯齿容错）
// - UI 几何换算纯函数
// 无 AppKit / Vision / ScreenCaptureKit 依赖，由 build.sh 独立门禁保护。

import CoreGraphics
import Foundation

/// 1:1 垂直原高 × 窄宽灰度采样帧（row 0 = 顶部，y 向下）
public struct LongScreenshotColumnFrame: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    fileprivate let rowSignatures: [RowSignature]

    public struct RowSignature: Sendable, Equatable {
        public let mean: Double
        public let weightedMean: Double
        public let contrast: Int
    }

    public init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width >= 3, height >= 8, pixels.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
        self.rowSignatures = Self.buildSignatures(pixels: pixels, width: width, height: height)
    }

    private static func buildSignatures(pixels: [UInt8], width: Int, height: Int) -> [RowSignature] {
        var rows = [RowSignature]()
        rows.reserveCapacity(height * 3)
        for y in 0..<height {
            let rowBase = y * width
            for column in 0..<3 {
                let range = ScrollSnapOffsetMatcher.columnRange(column, width: width)
                let start = range.lowerBound
                let end = range.upperBound
                var sum = 0
                var weighted = 0
                var weights = 0
                var low = 255
                var high = 0
                for x in start..<end {
                    let value = Int(pixels[rowBase + x])
                    let weight = (x - start) % 7 + 1
                    sum += value
                    weighted += value * weight
                    weights += weight
                    if value < low { low = value }
                    if value > high { high = value }
                }
                let count = max(1, end - start)
                rows.append(RowSignature(
                    mean: Double(sum) / Double(count),
                    weightedMean: Double(weighted) / Double(max(1, weights)),
                    contrast: high - low
                ))
            }
        }
        // 邻域垂直结构增强：平坦区域也能借上下行差异识别出移动
        let radius = max(1, height / 20)
        var enhanced = rows
        for y in 0..<height {
            for column in 0..<3 {
                let idx = y * 3 + column
                let row = rows[idx]
                let above = rows[max(0, y - radius) * 3 + column]
                let below = rows[min(height - 1, y + radius) * 3 + column]
                guard row.contrast < 20, above.contrast < 20, below.contrast < 20 else { continue }
                let verticalContrast = max(row.mean, max(above.mean, below.mean)) - min(row.mean, min(above.mean, below.mean))
                if Int(verticalContrast) > row.contrast {
                    enhanced[idx] = RowSignature(
                        mean: row.mean,
                        weightedMean: row.weightedMean,
                        contrast: Int(verticalContrast)
                    )
                }
            }
        }
        return enhanced
    }
}

/// 垂直位移匹配结果
public struct LongScreenshotOffsetMatch: Sendable, Equatable {
    /// offset > 0：页面向下滚动了 offset 像素（current[y] 对应 previous[y + offset]）
    /// offset < 0：页面向上回滚
    /// offset == 0：未滚动
    public let offsetPx: Int
    /// 平均像素误差（0~255，越小越精确）
    public let error: Double
    /// 是否由 Vision 提议快速验证通过
    public let fromVisionHint: Bool
}

/// 对齐 Brkgng/ScrollSnap 的 1:1 垂直高度 3 列独立投票匹配器
public enum ScrollSnapOffsetMatcher {

    public static let maximumSampleWidth = 96
    public static let defaultMaximumPixelError = 6.5

    static func columnRange(_ column: Int, width: Int) -> Range<Int> {
        // 避开左右最外侧边缘与滚动条
        let margin = min(3, width / 12)
        let lo = max(margin, column * width / 3)
        let hi = min(width - margin, (column + 1) * width / 3)
        return lo..<max(lo + 1, hi)
    }

    /// 估算 `current` 相对 `previous` 的精确 1px 垂直位移。
    /// - Parameter visionHints: 来自 VNTranslationalImageRegistrationRequest 的可选候选位移（可同时传 ±ty）
    public static func estimateOffset(
        current: LongScreenshotColumnFrame,
        previous: LongScreenshotColumnFrame,
        visionHints: [Int] = [],
        maxOffsetFraction: Double = 0.85,
        maximumPixelError: Double = defaultMaximumPixelError
    ) -> LongScreenshotOffsetMatch? {
        guard current.width == previous.width,
              current.height == previous.height,
              current.height >= 8 else { return nil }

        if current.pixels == previous.pixels {
            return LongScreenshotOffsetMatch(offsetPx: 0, error: 0, fromVisionHint: false)
        }

        let height = current.height
        let maxOffset = Int((Double(height) * maxOffsetFraction).rounded(.down))
        guard maxOffset >= 1 else { return nil }

        let weights = computeColumnWeights(current: current, previous: previous)
        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0 else { return nil }
        let requiredWeight = totalWeight / 2

        // 1. 优先校验 Vision 提议候选（命中误差 <= 1.2 直接秒回，Apple Silicon 极快）
        for hint in visionHints where abs(hint) <= maxOffset {
            let errs = columnErrors(current: current, previous: previous, offset: hint, coarse: false)
            let valid = (0..<3).filter { weights[$0] > 0 && errs[$0].isFinite }
            let wSum = valid.reduce(0) { $0 + weights[$1] }
            if wSum > requiredWeight && valid.allSatisfy({ errs[$0] <= 1.5 }) {
                let weightedErr = valid.reduce(0.0) { $0 + errs[$1] * Double(weights[$1]) } / Double(wSum)
                return LongScreenshotOffsetMatch(offsetPx: hint, error: weightedErr, fromVisionHint: true)
            }
        }

        // 2. 全位移空间行签名粗筛（-maxOffset...maxOffset，不跳漏任何位置！）
        var candidateSet = Set<Int>()
        var coarsePerCol: [[(offset: Int, err: Double)]] = [[], [], []]
        for c in 0..<3 where weights[c] > 0 {
            coarsePerCol[c].reserveCapacity(maxOffset * 2 + 1)
        }
        for offset in (-maxOffset)...maxOffset {
            let errs = columnErrors(current: current, previous: previous, offset: offset, coarse: true)
            for c in 0..<3 where weights[c] > 0 && errs[c].isFinite {
                coarsePerCol[c].append((offset: offset, err: errs[c]))
            }
        }
        for c in 0..<3 where !coarsePerCol[c].isEmpty {
            let top = coarsePerCol[c].sorted { $0.err < $1.err }.prefix(4)
            for item in top {
                for d in (item.offset - 2)...(item.offset + 2) where abs(d) <= maxOffset {
                    candidateSet.insert(d)
                }
            }
        }
        for hint in visionHints where abs(hint) <= maxOffset {
            for d in (hint - 2)...(hint + 2) where abs(d) <= maxOffset {
                candidateSet.insert(d)
            }
        }
        candidateSet.insert(0)
        guard !candidateSet.isEmpty else { return nil }

        // 3. 候选集 1:1 像素级精验（丢弃误差最大的 1/3 行！）
        let sortedCandidates = candidateSet.sorted()
        var checked: [(offset: Int, errors: [Double])] = []
        checked.reserveCapacity(sortedCandidates.count)
        for off in sortedCandidates {
            checked.append((
                offset: off,
                errors: columnErrors(current: current, previous: previous, offset: off, coarse: false)
            ))
        }

        let minima = (0..<3).map { col in
            checked.map { $0.errors[col] }.min() ?? .infinity
        }
        let reliable = (0..<3).filter { weights[$0] > 0 && minima[$0] <= maximumPixelError }
        guard reliable.reduce(0, { $0 + weights[$1] }) > requiredWeight else {
            return nil
        }

        // 亚像素抗锯齿容错：不同列允许 ±1px 的最佳位移差
        var agreeing: [(offset: Int, error: Double)] = []
        for candidate in checked {
            let columns = reliable.filter { col in
                candidate.errors[col] <= maximumPixelError &&
                checked.contains { neighbor in
                    abs(neighbor.offset - candidate.offset) <= 1 &&
                    neighbor.errors[col] <= minima[col] + 0.5
                }
            }
            let wSum = columns.reduce(0) { $0 + weights[$1] }
            guard wSum > requiredWeight else { continue }
            let weightedErr = columns.reduce(0.0) { $0 + candidate.errors[$1] * Double(weights[$1]) } / Double(wSum)
            agreeing.append((offset: candidate.offset, error: weightedErr))
        }

        // 若有完全匹配解，优先误差最小；误差相等优先位移更小（防周期重复）
        guard let best = agreeing.min(by: { lhs, rhs in
            if abs(lhs.error - rhs.error) < 1e-6 {
                return abs(lhs.offset) < abs(rhs.offset)
            }
            return lhs.error < rhs.error
        }) else {
            return nil
        }

        return LongScreenshotOffsetMatch(
            offsetPx: best.offset,
            error: best.error,
            fromVisionHint: visionHints.contains(best.offset)
        )
    }

    private static func computeColumnWeights(
        current: LongScreenshotColumnFrame,
        previous: LongScreenshotColumnFrame
    ) -> [Int] {
        let h = current.height
        return (0..<3).map { col in
            var first: Int?
            var last = 0
            var count = 0
            for y in 0..<h {
                let c1 = current.rowSignatures[y * 3 + col].contrast
                let c2 = previous.rowSignatures[y * 3 + col].contrast
                if max(c1, c2) >= 20 {
                    if first == nil { first = y }
                    last = y
                    count += 1
                }
            }
            guard count >= max(4, h / 10), let f = first else { return 0 }
            return last - f + 1
        }
    }

    private static func columnErrors(
        current: LongScreenshotColumnFrame,
        previous: LongScreenshotColumnFrame,
        offset: Int,
        coarse: Bool
    ) -> [Double] {
        let h = current.height
        let w = current.width
        let overlapHeight = h - abs(offset)
        guard overlapHeight > 0 else { return [.infinity, .infinity, .infinity] }

        // 粗筛抽 36 行极速扫完整个位移空间；精验抽 144 行锁死 ±0px！
        let sampleCount = min(coarse ? 36 : 144, overlapHeight)
        let curBaseOffset = max(0, -offset)
        let prevBaseOffset = max(0, offset)

        var out: [Double] = [.infinity, .infinity, .infinity]
        for col in 0..<3 {
            let range = columnRange(col, width: w)
            let startX = range.lowerBound
            let endX = range.upperBound
            var rowErrors: [Double] = []
            rowErrors.reserveCapacity(sampleCount)

            for sample in 0..<sampleCount {
                let y = (sample * 2 + 1) * overlapHeight / (sampleCount * 2)
                let curY = y + curBaseOffset
                let prevY = y + prevBaseOffset
                let a = current.rowSignatures[curY * 3 + col]
                let b = previous.rowSignatures[prevY * 3 + col]
                // 跳过两边都几乎纯白的平淡行（留白不参与误差平均，彻底抗宽屏大留白）
                guard max(a.contrast, b.contrast) >= 20 else { continue }
                if coarse {
                    rowErrors.append((abs(a.mean - b.mean) + abs(a.weightedMean - b.weightedMean)) * 0.5)
                } else {
                    let curRow = curY * w
                    let prevRow = prevY * w
                    var diff = 0
                    for x in startX..<endX {
                        let d = Int(current.pixels[curRow + x]) - Int(previous.pixels[prevRow + x])
                        diff += d < 0 ? -d : d
                    }
                    rowErrors.append(Double(diff) / Double(max(1, endX - startX)))
                }
            }

            guard rowErrors.count >= 4 else { continue }
            rowErrors.sort()
            // 截尾平均（Trimmed Mean）：直接扔掉误差最大的前 1/3 行！
            // 粘性顶栏、粘性底栏、斜向半透明水印与闪烁光标都会被自然剔除，剩下的 2/3 是纯净正文！
            let keepCount = max(3, (rowErrors.count * 2) / 3)
            var sum = 0.0
            for i in 0..<keepCount { sum += rowErrors[i] }
            out[col] = sum / Double(keepCount)
        }
        return out
    }
}

/// 长截图全局参数与 UI 几何纯函数
public struct LongScreenshotConfig: Sendable, Equatable {
    /// 合成后最大像素高度（防无限网页爆内存，默认 24,000px）
    public var maxTotalHeight: Int = 24_000
    public var maxFrames: Int = 400
    public init() {}
}

public enum LongScreenshotPolicy {

    /// 采集期侧边实时缩略预览浮窗的停靠矩形（右侧优先，放不下翻左侧）
    public static func previewPanelFrame(
        selectionGlobalRect sel: CGRect,
        screenVisibleFrame sf: CGRect,
        panelWidth: CGFloat = 216,
        panelHeight: CGFloat = 340,
        margin: CGFloat = 12
    ) -> CGRect {
        let h = min(panelHeight, max(200, sf.height - 24))
        let w = min(panelWidth, max(168, sf.width - 24))
        var x = sel.maxX + margin
        if x + w > sf.maxX - 8 {
            let leftX = sel.minX - margin - w
            if leftX >= sf.minX + 8 {
                x = leftX
            } else {
                x = max(sf.minX + 8, min(sel.maxX - w - margin, sf.maxX - w - 8))
            }
        }
        let idealY = sel.maxY - h
        let y = max(sf.minY + 8, min(idealY, sf.maxY - h - 8))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func editorFitCanvasRect(
        imagePointSize: CGSize,
        screenVisibleFrame sf: CGRect,
        topReserve: CGFloat = 54,
        bottomReserve: CGFloat = 86,
        sideReserve: CGFloat = 48
    ) -> CGRect {
        let availW = max(120, sf.width - sideReserve * 2)
        let availH = max(120, sf.height - topReserve - bottomReserve)
        guard imagePointSize.width > 0, imagePointSize.height > 0 else {
            return CGRect(x: sf.midX - 150, y: sf.midY - 150, width: 300, height: 300)
        }
        let scale = min(1.0, min(availW / imagePointSize.width, availH / imagePointSize.height))
        let w = max(60, (imagePointSize.width * scale).rounded())
        let h = max(60, (imagePointSize.height * scale).rounded())
        let x = sf.minX + sideReserve + ((availW - w) / 2).rounded()
        let y = sf.minY + bottomReserve + ((availH - h) / 2).rounded()
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func editorScrollViewportRect(
        imagePointSize: CGSize,
        screenVisibleFrame sf: CGRect,
        topReserve: CGFloat = 54,
        bottomReserve: CGFloat = 86,
        sideReserve: CGFloat = 48
    ) -> CGRect {
        let availW = max(160, sf.width - sideReserve * 2)
        let availH = max(160, sf.height - topReserve - bottomReserve)
        let safeW = imagePointSize.width > 0 ? min(availW, imagePointSize.width) : min(availW, 600)
        let w = max(160, safeW.rounded())
        let h = min(availH, max(160, imagePointSize.height > 0 ? imagePointSize.height : availH)).rounded()
        let x = sf.minX + sideReserve + ((availW - w) / 2).rounded()
        let y = sf.minY + bottomReserve + ((availH - h) / 2).rounded()
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func pinInitialRect(
        imagePointSize: CGSize,
        screenVisibleFrame sf: CGRect,
        maxWidthFraction: CGFloat = 0.72,
        maxHeightFraction: CGFloat = 0.80
    ) -> CGRect {
        guard imagePointSize.width > 0, imagePointSize.height > 0 else {
            return CGRect(x: sf.midX - 150, y: sf.midY - 150, width: 300, height: 300)
        }
        let maxW = max(120, sf.width * maxWidthFraction)
        let maxH = max(120, sf.height * maxHeightFraction)
        let scale = min(1.0, min(maxW / imagePointSize.width, maxH / imagePointSize.height))
        let w = max(60, (imagePointSize.width * scale).rounded())
        let h = max(60, (imagePointSize.height * scale).rounded())
        return CGRect(
            x: (sf.midX - w / 2).rounded(),
            y: (sf.midY - h / 2).rounded(),
            width: w,
            height: h
        )
    }

    public static func displayLocalSourceRect(
        globalRect: CGRect,
        displayFrame: CGRect
    ) -> CGRect {
        let localX = globalRect.minX - displayFrame.minX
        let localY = displayFrame.maxY - globalRect.maxY
        let clampedX = max(0, min(localX, displayFrame.width))
        let clampedY = max(0, min(localY, displayFrame.height))
        let maxW = max(0, displayFrame.width - clampedX)
        let maxH = max(0, displayFrame.height - clampedY)
        return CGRect(
            x: clampedX,
            y: clampedY,
            width: max(0, min(globalRect.width, maxW)),
            height: max(0, min(globalRect.height, maxH))
        )
    }
}
