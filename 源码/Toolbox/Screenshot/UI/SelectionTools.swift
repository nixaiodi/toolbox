
/// 工具选择状态机 + 历史（撤销/重做）动作扩展（2026-08-24，F4-12 重构）。
/// 独立成文件：主视图保持 ≤800 行纪律；状态机语义见 AGENTS 决策日志。
extension SelectionView {

    func undo() {
        guard engine.undo() else { HUD.show("没有可撤销的操作"); return }
        clearSelectionIfInvalidated()   // F4-11：撤销删掉的若是选中项，清掉防幽灵虚线框
        changed()
        HUD.show("已撤销 ⌘Z")
    }
    func redo() {
        guard engine.redo() else { HUD.show("没有可重做的操作"); return }
        clearSelectionIfInvalidated()   // F4-11：同上
        changed()
        HUD.show("已重做 ⇧⌘Z")
    }

    /// 工具选择状态机（F4-12 定稿，docs/F4-12 方案 §4.1）：
    /// - 单击工具 = 激活 + 载入该工具会话内默认参数（颜色/大小互不串味）+ 回调展开二级选项面板
    /// - 再次点击同一工具 = 取消（面板一并收起）
    /// - 马赛克/橡皮的矩形⇄画笔改由面板点选（决策#5：三段式循环废除）
    @discardableResult
    func applyToolSelection(_ kind: ToolKind?) -> String? {
        if kind != nil {
            if ocr.isActiveOrLoading {
                exitOCRMode()
            } else {
                ocr.clearToastOnly(on: self)
            }
            if translate.isActiveOrLoading {
                exitTranslateMode()
            } else {
                translate.clearToastOnly(on: self)
            }
        }
        // 切工具前落库进行中的滚轮/滑条调整与打开中的行内编辑器
        commitWidthEdit()
        // F4-12 优化#2：切工具前提交打开中的注释/文字编辑器（输入不丢、直接落库）。
        // 否则编辑器开着时气泡预览盖在视图层——橡皮擦"擦不掉"的假象与首笔被吞的根源。
        finishCalloutEditor(committing: true, announceSelection: false)
        finishTextEditor(committing: true)
        guard let k = kind else {
            guard tool != nil else { return nil }
            tool = nil
            HUD.show("已取消工具 · 拖动选区可移动位置")
            onToolActivated?(nil)
            return "deselected"
        }
        if tool == k {
            tool = nil
            HUD.show("已取消\(k.displayName) · 拖动选区可移动位置")
            onToolActivated?(nil)
            return "deselected"
        }
        tool = k
        colorIndex = toolDefaults[k]?.colorIndex ?? 0   // 颜色仍按工具槽位记忆；
        // 粗细不恢复（2026-09-07 用户裁定）：会话级全局粗细跨工具统一，切换不串值
        switch k {
        case .mosaic:
            ensureMosaicBaseIfNeeded()
            HUD.show("已选 马赛克 · \(mosaicMode == .rect ? "方框遮盖" : "画笔涂抹")（面板可切换）")
        case .callout:
            ensureGlassBackdropIfNeeded()
            HUD.show("已选 \(k.displayName)")
        case .eraser:
            HUD.show("已选 橡皮擦 · \(eraserMode == .rect ? "框选擦除" : "画笔擦除")（面板可切换）")
        case .arrow:
            HUD.show(arrowAsLine ? "已选 直线（面板可切回箭头）" : "已选 箭头（面板可切直线）")
        case .rectangle:
            HUD.show(rectAsEllipse ? "已选 圆形（面板可切回方框）" : "已选 方框（面板可切圆形）")
        default:
            HUD.show("已选 \(k.displayName)")
        }
        onToolActivated?(k)
        return "selected"
    }
}
