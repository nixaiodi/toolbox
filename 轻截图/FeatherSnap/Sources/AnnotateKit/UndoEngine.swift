import Foundation

/// 画布状态（可被命令栈管理）
public struct CanvasState: Sendable {
    public var items: [Annotation] = []
    public var nextCounter: Int = 1

    public init() {}
}

/// 命令模式撤销/重做（设计文档 §5.2，栈深上限 100）
public protocol CanvasCommand {
    func apply(_ s: inout CanvasState)
    func revert(_ s: inout CanvasState)
}

public struct AddAnnotationCommand: CanvasCommand {
    let item: Annotation

    public init(_ item: Annotation) { self.item = item }

    public func apply(_ s: inout CanvasState) {
        s.items.append(item)
        if item.counterValue != nil { s.nextCounter += 1 }
    }

    public func revert(_ s: inout CanvasState) {
        if let last = s.items.last, last.id == item.id { s.items.removeLast() }
        if item.counterValue != nil { s.nextCounter = max(1, s.nextCounter - 1) }
    }
}

public struct RemoveAnnotationCommand: CanvasCommand {
    let item: Annotation

    public init(_ item: Annotation) { self.item = item }

    public func apply(_ s: inout CanvasState) {
        s.items.removeAll { $0.id == item.id }
        if item.counterValue != nil { s.nextCounter = max(1, s.nextCounter - 1) }
    }

    public func revert(_ s: inout CanvasState) {
        s.items.append(item)
        if item.counterValue != nil { s.nextCounter += 1 }
    }
}

public struct RemoveManyAnnotationCommand: CanvasCommand {
    let items: [Annotation]   // 按原顺序保存，撤销时按序还原

    public init(_ items: [Annotation]) { self.items = items }

    public func apply(_ s: inout CanvasState) {
        let ids = Set(items.map(\.id))
        s.items.removeAll { ids.contains($0.id) }
        for it in items where it.counterValue != nil {
            s.nextCounter = max(1, s.nextCounter - 1)
        }
    }

    public func revert(_ s: inout CanvasState) {
        s.items.append(contentsOf: items)
        for it in items where it.counterValue != nil { s.nextCounter += 1 }
    }
}

/// 替换标注（选中元素的几何编辑收笔时落栈）：拖拽过程用 mutateItem 静默修改，
/// mouseUp 时先静默还原 old 再 perform 本命令，撤销/重做即完整往返。
/// ⚠️ apply 后数组持有 new，revert 按 id 定位——因此 init 强制 new 继承 old 的 id
/// （几何编辑不改变标注身份），否则撤销将找不到元素（2026-08-24 SelfTest 抓获）。
public struct ReplaceAnnotationCommand: CanvasCommand {
    let id: UUID
    let old: Annotation
    let new: Annotation

    public init(old: Annotation, new: Annotation) {
        self.id = old.id
        self.old = old
        var n = new
        n.id = old.id
        self.new = n
    }

    public func apply(_ s: inout CanvasState) {
        guard let i = s.items.firstIndex(where: { $0.id == id }) else { return }
        s.items[i] = new
    }

    public func revert(_ s: inout CanvasState) {
        guard let i = s.items.firstIndex(where: { $0.id == id }) else { return }
        s.items[i] = old
    }
}

/// 批量替换（选区范围调整收笔时落栈，2026-08-24）：拖拽全程静默 mutate，
/// mouseUp 先还原快照再 perform 本命令——撤销/重做即完整往返。
/// ⚠️ 与 ReplaceAnnotationCommand 同纪律：按下标继承 old 的 id（几何重映射不改身份）。
public struct ReplaceAllItemsCommand: CanvasCommand {
    let old: [Annotation]
    let new: [Annotation]

    public init(old: [Annotation], new: [Annotation]) {
        precondition(old.count == new.count, "批量替换必须一一对应")
        var n = new
        for i in n.indices { n[i].id = old[i].id }
        self.old = old
        self.new = n
    }

    public func apply(_ s: inout CanvasState) { s.items = new }
    public func revert(_ s: inout CanvasState) { s.items = old }
}

public extension CanvasState {
    /// 下一个数字 = 当前未被占用的最小正整数（2026-08-24 用户裁定）：
    /// 标注 1..5 后删除 3 → 再标注补 3、继续则 6；既有项永不改号（领取制不变）。
    var nextGapCounter: Int {
        let claimed = Set(items.compactMap(\.counterValue))
        var n = 1
        while claimed.contains(n) { n += 1 }
        return n
    }
}

/// 撤销/重做引擎。非 MainActor 限定，由宿主决定线程归属。
public final class UndoEngine {

    public private(set) var state = CanvasState()
    private var undoStack: [CanvasCommand] = []
    private var redoStack: [CanvasCommand] = []
    private let limit = 100

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var items: [Annotation] { state.items }

    /// 轻量属性编辑（选中标注滚轮调整宽度）：不进撤销栈
    public func mutateItem(at idx: Int, _ body: (inout Annotation) -> Void) {
        guard state.items.indices.contains(idx) else { return }
        var it = state.items[idx]
        body(&it)
        state.items[idx] = it
    }

    public func perform(_ command: CanvasCommand) {
        var s = state
        command.apply(&s)
        state = s
        undoStack.append(command)
        if undoStack.count > limit { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    @discardableResult
    public func undo() -> Bool {
        guard let cmd = undoStack.popLast() else { return false }
        var s = state
        cmd.revert(&s)
        state = s
        redoStack.append(cmd)
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let cmd = redoStack.popLast() else { return false }
        var s = state
        cmd.apply(&s)
        state = s
        undoStack.append(cmd)
        return true
    }

    /// 删除最顶层标注（⌫），返回被删项（供工具栏刷新）；空画布返回 nil。
    @discardableResult
    public func removeTop() -> Annotation? {
        guard let top = state.items.last else { return nil }
        perform(RemoveAnnotationCommand(top))
        return top
    }

    public func reset() {
        state = CanvasState()
        undoStack.removeAll()
        redoStack.removeAll()
    }
}
