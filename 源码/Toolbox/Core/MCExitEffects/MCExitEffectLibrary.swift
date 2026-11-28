// Copyright 2026 Toolbox. All rights reserved.
// Derived in part from Exit (https://github.com/kadaliao/exit), MIT License.
//
// MCExitEffectLibrary.swift
// 内置 Metal 特效加载、后台编译管线与 GPU 慢帧熔断守卫。

import AppKit
import CryptoKit
import Metal

/// 单个已加载的内置特效。
final class MCExitEffect: Identifiable, ObservableObject {
  let id: String
  let url: URL
  @Published var meta: MCExitEffectMeta
  @Published var pipeline: MTLRenderPipelineState?
  @Published var error: String?
  @Published var stoppedByGuard = false

  var slowFrames = 0
  var sourceHash: String?

  var isReady: Bool { pipeline != nil && !stoppedByGuard }

  init(id: String, url: URL, meta: MCExitEffectMeta) {
    self.id = id
    self.url = url
    self.meta = meta
  }
}

/// GPU 熔断护卫：单帧 GPU 超时、页错误或连续 3 帧慢帧（> 0.25s）时停用该特效。
enum MCExitEffectGuard {
  private static let key = "mcExitDisabledEffects"
  static let frameLimit: Double = 0.25

  static func hash(_ source: String) -> String {
    SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  static func reason(id: String, source: String) -> String? {
    guard let entry = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String]])?[id],
          entry.count == 2,
          entry[0] == hash(source) else { return nil }
    return entry[1]
  }

  static func remember(id: String, hash: String, reason: String) {
    var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
    all[id] = [hash, reason]
    UserDefaults.standard.set(all, forKey: key)
  }

  static func watch(_ commandBuffer: MTLCommandBuffer, effect: MCExitEffect) {
    commandBuffer.addCompletedHandler { cb in
      let seconds = cb.gpuEndTime - cb.gpuStartTime
      let code = (cb.error as NSError?).flatMap { MTLCommandBufferError.Code(rawValue: UInt($0.code)) }
      let fatal = cb.status == .error && (code == .timeout || code == .pageFault)
      let slow = cb.status == .completed && seconds > frameLimit

      DispatchQueue.main.async {
        if fatal {
          let msg = "GPU 执行异常（\(cb.error?.localizedDescription ?? "超时")）已自动停用"
          MCExitEffectLibrary.shared.disable(effect, persist: true, reason: msg)
        } else if cb.status == .completed {
          effect.slowFrames = slow ? effect.slowFrames + 1 : 0
          if effect.slowFrames >= 3 {
            let ms = Int((seconds * 1000).rounded())
            MCExitEffectLibrary.shared.disable(effect, persist: false, reason: "GPU 单帧耗时过高（\(ms)ms）本会话已停用")
          }
        }
      }
    }
  }
}

/// 管理调度中心内置关闭特效的加载与编译（无 FSEvents 常驻监听，无网络请求）。
final class MCExitEffectLibrary: ObservableObject {
  static let shared = MCExitEffectLibrary()

  /// 内置 12 个关窗特效的展示顺序（供 UI 下拉列表与随机池使用）。
  static let builtInCatalog: [(id: String, zhName: String)] = [
    ("shatter", "玻璃碎裂"),
    ("black-hole", "黑洞"),
    ("burn", "燃烧"),
    ("oldtv", "老电视"),
    ("pixel-dissolve", "像素消散"),
    ("dust", "灰飞烟灭"),
    ("sticker-peel", "贴纸撕下"),
    ("vacuum", "吸入光标"),
    ("melt", "融化"),
    ("confetti", "彩纸礼花"),
    ("ascii", "字符矩阵"),
    ("glitch", "故障"),
  ]

  @Published private(set) var effects: [MCExitEffect] = []

  private let compileQueue = DispatchQueue(label: "com.toolbox.mcexit.compile", qos: .userInitiated)
  private var hasStartedLoad = false
  private var prelude: String = ""

  private init() {}

  func ensureLoaded() {
    guard !hasStartedLoad else { return }
    hasStartedLoad = true
    loadAll()
  }

  func effect(id: String) -> MCExitEffect? {
    effects.first { $0.id == id }
  }

  func readyEffectIDs(for event: MCExitEventKind = .close) -> [String] {
    effects.filter { $0.isReady && $0.meta.events.contains(event) }.map(\.id)
  }

  func disable(_ effect: MCExitEffect, persist: Bool, reason: String) {
    guard effect.pipeline != nil else { return }
    Logger.warning("MCExit effect disabled: \(effect.id) — \(reason)", module: "MCExit")
    if persist, let hash = effect.sourceHash {
      MCExitEffectGuard.remember(id: effect.id, hash: hash, reason: reason)
    }
    effect.pipeline = nil
    effect.error = reason
    effect.stoppedByGuard = true
    objectWillChange.send()
  }

  // MARK: - Private

  private static func effectsFolderURL() -> URL? {
    if let res = Bundle.main.resourceURL?.appendingPathComponent("Effects", isDirectory: true),
       FileManager.default.fileExists(atPath: res.appendingPathComponent("prelude.metal").path) {
      return res
    }
    // 未打包调试回退：源码/Toolbox/Core/MCExitEffects -> 源码/Toolbox/Resources/Effects
    let sourceFallback = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Resources/Effects", isDirectory: true)
    if FileManager.default.fileExists(atPath: sourceFallback.appendingPathComponent("prelude.metal").path) {
      return sourceFallback
    }
    return nil
  }

  private func loadAll() {
    guard let folder = Self.effectsFolderURL(),
          let device = MCExitRenderer.shared.device else {
      Logger.warning("MCExit Effects folder or Metal device unavailable", module: "MCExit")
      return
    }
    guard let preludeSource = try? String(contentsOf: folder.appendingPathComponent("prelude.metal"), encoding: .utf8) else {
      Logger.warning("MCExit prelude.metal missing", module: "MCExit")
      return
    }
    self.prelude = preludeSource

    let orderMap = Dictionary(uniqueKeysWithValues: Self.builtInCatalog.enumerated().map { ($0.element.id, $0.offset) })
    let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    let metalFiles = items
      .filter { $0.pathExtension == "metal" && $0.lastPathComponent != "prelude.metal" }
      .sorted {
        let idxA = orderMap[$0.deletingPathExtension().lastPathComponent] ?? Int.max
        let idxB = orderMap[$1.deletingPathExtension().lastPathComponent] ?? Int.max
        if idxA != idxB { return idxA < idxB }
        return $0.lastPathComponent < $1.lastPathComponent
      }

    var loaded: [MCExitEffect] = []
    for url in metalFiles {
      let id = url.deletingPathExtension().lastPathComponent
      let src = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
      let meta = MCExitEffectMeta.parse(source: src, fallbackName: id)
      let effect = MCExitEffect(id: id, url: url, meta: meta)
      loaded.append(effect)
    }
    self.effects = loaded

    for effect in loaded {
      compile(effect, device: device, prelude: preludeSource)
    }
  }

  private func compile(_ effect: MCExitEffect, device: MTLDevice, prelude: String) {
    let url = effect.url
    compileQueue.async { [weak self] in
      guard let self else { return }
      guard let src = try? String(contentsOf: url, encoding: .utf8) else { return }
      let hash = MCExitEffectGuard.hash(src)

      if let guardReason = MCExitEffectGuard.reason(id: effect.id, source: src) {
        DispatchQueue.main.async {
          effect.sourceHash = hash
          effect.error = guardReason
          effect.stoppedByGuard = true
          self.objectWillChange.send()
        }
        return
      }

      let fullSource = prelude + "\n#line 1 \"\(url.lastPathComponent)\"\n" + src
      do {
        let lib = try device.makeLibrary(source: fullSource, options: MTLCompileOptions())
        guard let vfn = lib.makeFunction(name: "exit_vertex"),
              let ffn = lib.makeFunction(name: "exit_fragment") else {
          DispatchQueue.main.async {
            effect.sourceHash = hash
            effect.error = "缺少 Metal 入口函数"
          }
          return
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: desc)

        DispatchQueue.main.async {
          effect.sourceHash = hash
          effect.pipeline = pipeline
          effect.error = nil
          self.objectWillChange.send()
        }
      } catch {
        Logger.warning("MCExit compile failed for \(effect.id): \(error.localizedDescription)", module: "MCExit")
        DispatchQueue.main.async {
          effect.sourceHash = hash
          effect.error = error.localizedDescription
        }
      }
    }
  }
}
