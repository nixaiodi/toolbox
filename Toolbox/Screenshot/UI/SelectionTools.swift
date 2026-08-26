
/// 工具选择状态机 + 历史（撤销/重做）动作扩展（2026-08-24）。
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

    /// 工具选择状态机（2026-08-24 用户裁定）：
    /// - 普通工具：点击激活；再次点击同一工具 → 取消（回到无工具态）
    /// - 马赛克/橡皮：首点选中方框默认 → 再点切换画笔/方框 → 第三点取消
    @discardableResult
    func applyToolSelection(_ kind: ToolKind?) -> String? {
        guard let k = kind else {
            guard tool != nil else { return nil }
            tool = nil
            didCycleSubmode = false
            HUD.show("已取消工具 · 拖动选区可移动位置")
            return "deselected"
        }
        if tool == k {
            if k == .mosaic || k == .eraser, !didCycleSubmode {
                didCycleSubmode = true
                if k == .mosaic {
                    mosaicMode = mosaicMode == .brush ? .rect : .brush
                    HUD.show(mosaicMode == .brush ? "马赛克·画笔涂抹" : "马赛克·方框遮盖")
                } else {
                    eraserMode = eraserMode == .brush ? .rect : .brush
                    HUD.show(eraserMode == .brush ? "橡皮擦·画笔擦除" : "橡皮擦·框选擦除")
                }
                return "submode-toggled"
            }
            tool = nil
            didCycleSubmode = false
            HUD.show("已取消\(k.displayName) · 拖动选区可移动位置")
            return "deselected"
        }
        tool = k
        didCycleSubmode = false
        if k == .mosaic {
            mosaicMode = .rect
            HUD.show("马赛克·方框遮盖（再次点击切换画笔）")
        } else if k == .eraser {
            eraserMode = .rect
            HUD.show("橡皮擦·框选擦除（再次点击切换画笔）")
        } else {
            HUD.show("已选 \(k.displayName)")
        }
        return "selected"
    }
}
