// Copyright 2026 Toolbox. All rights reserved.
//
// ScreenRecordingAnnotationTests.swift
// 录屏期批注与热键纯逻辑门禁测试：
// 覆盖默认批注热键 ⌃⌥D、三键互查与系统/应用内撞键、
// 画笔 <2pt 采样节流、退化矩形/椭圆拦截、撤销/清空与 100 笔 FIFO 上限淘汰。

import CoreGraphics
import Foundation

private var passedCount = 0

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        fputs("❌ ScreenRecordingAnnotationTests FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
    passedCount += 1
}

@main
struct ScreenRecordingAnnotationTests {
    static func main() {
        // 1. 默认批注热键契约：kVK_ANSI_D (2) + ⌃⌥ (0x1800) == "⌃⌥D"
        let defaultAnnotate = HotkeyCombo(keyCode: 2, modifiers: HotkeyCombo.control | HotkeyCombo.option)
        check(defaultAnnotate.keyCode == 2, "默认批注键码应为 2 (D)")
        check(defaultAnnotate.modifiers == 0x1800, "默认批注修饰键应为 0x1800 (⌃⌥)")
        check(defaultAnnotate.displayFull == "⌃⌥D", "默认批注热键展示文案应为 ⌃⌥D")

        let defaultStop = HotkeyCombo(keyCode: 18, modifiers: HotkeyCombo.command)     // ⌘1
        let defaultPause = HotkeyCombo(keyCode: 19, modifiers: HotkeyCombo.command)    // ⌘2
        let clipboardCombo = HotkeyCombo(keyCode: 9, modifiers: HotkeyCombo.option)    // ⌥V

        // 2. 三键互查与系统/剪贴板撞键检测
        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: defaultAnnotate.keyCode,
                modifiers: defaultAnnotate.modifiers,
                otherRecordingKeys: [
                    (label: "结束并保存", keyCode: defaultStop.keyCode, modifiers: defaultStop.modifiers),
                    (label: "暂停 / 继续", keyCode: defaultPause.keyCode, modifiers: defaultPause.modifiers),
                ],
                otherAppHotkeys: [
                    (label: "剪贴板晾衣绳", keyCode: clipboardCombo.keyCode, modifiers: clipboardCombo.modifiers)
                ]
            ) == nil,
            "默认 ⌘1 / ⌘2 / ⌃⌥D 与剪贴板 ⌥V 之间不应存在冲突"
        )

        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: defaultStop.keyCode,
                modifiers: defaultStop.modifiers,
                otherRecordingKeys: [
                    (label: "暂停 / 继续", keyCode: defaultPause.keyCode, modifiers: defaultPause.modifiers),
                    (label: "屏幕批注", keyCode: defaultStop.keyCode, modifiers: defaultStop.modifiers),
                ]
            ) != nil,
            "三键中任意两键相同必须提示冲突"
        )

        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: defaultPause.keyCode,
                modifiers: defaultPause.modifiers,
                otherRecordingKeys: [
                    (label: "结束并保存", keyCode: defaultStop.keyCode, modifiers: defaultStop.modifiers),
                    (label: "暂停 / 继续", keyCode: defaultPause.keyCode, modifiers: defaultPause.modifiers),
                ]
            ) != nil,
            "批注热键与暂停热键相同时必须提示冲突"
        )

        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: 12,
                modifiers: HotkeyCombo.command,
                otherRecordingKeys: [
                    (label: "结束并保存", keyCode: defaultStop.keyCode, modifiers: defaultStop.modifiers),
                    (label: "暂停 / 继续", keyCode: defaultPause.keyCode, modifiers: defaultPause.modifiers),
                ]
            ) != nil,
            "⌘Q 系统保留键必须报错"
        )

        check(
            ScreenRecordingPolicy.hotkeyConflictMessage(
                keyCode: clipboardCombo.keyCode,
                modifiers: clipboardCombo.modifiers,
                otherRecordingKeys: [
                    (label: "结束并保存", keyCode: defaultStop.keyCode, modifiers: defaultStop.modifiers),
                    (label: "暂停 / 继续", keyCode: defaultPause.keyCode, modifiers: defaultPause.modifiers),
                ],
                otherAppHotkeys: [
                    (label: "剪贴板晾衣绳", keyCode: clipboardCombo.keyCode, modifiers: clipboardCombo.modifiers)
                ]
            ) != nil,
            "与剪贴板热键撞车必须报错"
        )

        // 3. 画笔 <2pt 最小采样距离节流
        var canvas = AnnotationCanvasState()
        canvas.activeTool = .pen
        canvas.beginStroke(at: CGPoint(x: 100, y: 100))
        check(!canvas.appendPoint(CGPoint(x: 101.0, y: 100.5)), "距离约 1.12pt (<2pt) 采样点应被丢弃")
        check(!canvas.appendPoint(CGPoint(x: 101.4, y: 101.4)), "距离约 1.98pt (<2pt) 采样点应被丢弃")
        check(canvas.appendPoint(CGPoint(x: 102.0, y: 100.0)), "距离恰好 2.0pt 应被保留")
        check(canvas.appendPoint(CGPoint(x: 110.0, y: 106.0)), "正常移动点应被保留")
        let penOutcome = canvas.finishStroke()
        check(penOutcome.added != nil && penOutcome.evictedID == nil, "有效画笔应成功入栈")
        check(penOutcome.added?.points.count == 3, "过滤后应只保留 3 个有效采样点")

        let filtered = AnnotationCanvasState.filterPenPoints([
            CGPoint(x: 0, y: 0),
            CGPoint(x: 0.5, y: 0.5),
            CGPoint(x: 1.0, y: 1.0),
            CGPoint(x: 3.0, y: 0.0),
            CGPoint(x: 3.5, y: 0.2),
            CGPoint(x: 6.0, y: 4.0),
        ])
        check(filtered.count == 3, "filterPenPoints 应正确滤除 <2pt 连续密集点")

        // 中点平滑分段与矢量路径检查
        let segments = AnnotationStroke.midpointQuadSegments(for: filtered)
        check(segments.count == 1, "3 点应生成 1 段二次贝塞尔平滑曲线")
        let cgPath = penOutcome.added?.makeCGPath()
        check(cgPath != nil && !cgPath!.isEmpty, "画笔应生成非空 CGPath")

        // 4. 退化矩形 / 椭圆拦截（宽或高 <3pt 不入栈）
        canvas.activeTool = .rect
        canvas.beginStroke(at: CGPoint(x: 50, y: 50))
        _ = canvas.appendPoint(CGPoint(x: 52.5, y: 90))
        let thinRect = canvas.finishStroke()
        check(thinRect.added == nil && canvas.count == 1, "宽度 2.5pt (<3pt) 的退化矩形不得入栈")

        canvas.activeTool = .ellipse
        canvas.beginStroke(at: CGPoint(x: 50, y: 50))
        _ = canvas.appendPoint(CGPoint(x: 90, y: 52.9))
        let flatEllipse = canvas.finishStroke()
        check(flatEllipse.added == nil && canvas.count == 1, "高度 2.9pt (<3pt) 的退化椭圆不得入栈")

        // 反向拖拽（右下 -> 左上）有效形状应规范化并正常入栈
        let validRectOutcome = canvas.commitShapeStroke(
            tool: .rect,
            start: CGPoint(x: 120, y: 140),
            end: CGPoint(x: 80, y: 100)
        )
        check(validRectOutcome.added != nil, "40x40 有效矩形应正常入栈")
        check(validRectOutcome.added?.rect == CGRect(x: 80, y: 100, width: 40, height: 40), "反向拖拽应规范化为正宽高 CGRect")
        check(canvas.count == 2, "当前画布应有 2 笔")

        // 5. 撤销与清空
        let undone = canvas.undo()
        check(undone?.id == validRectOutcome.added?.id && canvas.count == 1, "撤销应移除最后一笔")
        let cleared = canvas.clearAll()
        check(cleared.count == 1 && canvas.isEmpty, "清空应移除全部残留笔迹")
        check(canvas.undo() == nil, "空画布继续撤销应安全返回 nil")

        // 6. 上限 100 笔 FIFO 淘汰
        var firstTenIDs: [UUID] = []
        for i in 0..<105 {
            let res = canvas.commitShapeStroke(
                tool: .ellipse,
                start: CGPoint(x: CGFloat(i), y: 10),
                end: CGPoint(x: CGFloat(i) + 10, y: 20)
            )
            check(res.added != nil, "第 \(i + 1) 笔有效椭圆应入栈")
            if i < 10, let id = res.added?.id {
                firstTenIDs.append(id)
            }
            if i < AnnotationCanvasState.maxStrokes {
                check(res.evictedID == nil, "未超过 100 笔上限前不应淘汰")
            } else {
                let expectedEvicted = firstTenIDs[i - AnnotationCanvasState.maxStrokes]
                check(res.evictedID == expectedEvicted, "超出 100 笔上限应按 FIFO 精确淘汰最旧笔迹")
            }
        }
        check(canvas.count == AnnotationCanvasState.maxStrokes, "超出后总数必须钳制在 100 笔")
        check(canvas.strokes.first?.id == firstTenIDs[5], "淘汰 5 笔后队首应为原第 6 笔")

        print("ScreenRecordingAnnotationTests: PASS (\(passedCount) checks)")
    }
}
