// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplayDDC.swift
// 外接屏 DDC/CI 硬件电源通道（私有 API 收敛点，macOS 大版本升级需回归）
//
// ⚠ 私有 API 纪律（PROJECT_CONVENTIONS.md R7）：
//   ① 无公开等价物：macOS 没有「只关某一块外接屏」的公开 API（pmset displaysleepnow
//      会连内建屏一起睡），DDC/CI 的 VCP 0xD6 是唯一能保留内建屏的硬件息屏路径。
//   ② 运行时探测三件套：dlopen 框架 → dlsym 三个 C 函数 → 用 CreateWithService
//      建出服务并读 EDID 头验证 ABI/总线，任一失败即不启用。
//   ③ 失败自动回退公开路径：ExternalDisplaySleepController 会改用全黑覆盖窗。
//   ④ 触碰点收敛在本文件；框架路径优先 macOS 27 的 DisplayTransportServices，
//      再回退 DisplayServices / IOAVService，Apple Silicon 与旧系统同一入口。
//
// 线程模型：所有 I²C 调用在私有串行队列；回调统一回主线程。空闲零 Timer、零轮询。

import Foundation
import IOKit

/// 外接屏 DDC/CI 硬件电源通道
final class ExternalDisplayDDC {

  static let shared = ExternalDisplayDDC()

  // MARK: - 私有 API 函数签名

  private typealias CreateWithServiceFn =
    @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
  private typealias WriteI2CFn =
    @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeRawPointer?, UInt32) -> IOReturn
  private typealias ReadI2CFn =
    @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> IOReturn

  private struct Symbols {
    let handle: UnsafeMutableRawPointer
    let createWithService: CreateWithServiceFn
    let writeI2C: WriteI2CFn
    let readI2C: ReadI2CFn
  }

  private static let frameworkPaths = [
    "/System/Library/Frameworks/IOKit.framework/IOKit",
    "/System/Library/PrivateFrameworks/DisplayTransportServices.framework/DisplayTransportServices",
    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
    "/System/Library/PrivateFrameworks/IOAVService.framework/IOAVService",
    "/System/Library/Frameworks/IOAVService.framework/IOAVService",
  ]

  private static let chipAddress: UInt32 = 0x37
  private static let dataAddress: UInt32 = 0x51

  // MARK: - 状态

  private let queue = DispatchQueue(label: "com.toolbox.externaldisplay.ddc", qos: .userInitiated)
  private let lock = NSLock()
  private var didLoad = false
  private var symbols: Symbols?

  private init() {}

  // MARK: - 探测

  /// 是否具备「框架 + 函数 + 可读 EDID 的外接 DCPAVServiceProxy」完整链路。
  /// 耗时约 50–150ms，调用方应放在后台队列。
  func probe() -> Bool {
    guard let symbols = loadSymbols() else { return false }
    let services = externalServices(symbols).filter { hasEDID($0, symbols: symbols) }
    let ok = !services.isEmpty
    Logger.info("ExternalDisplayDDC: probe \(ok ? "可用" : "不可用")（外接服务 \(services.count) 个）", module: "ExternalDisplay")
    return ok
  }

  // MARK: - 电源

  /// 异步发送 DDC 电源指令；completion 回主线程，参数 = 指令是否成功写入 I²C。
  func setPower(on: Bool, completion: @escaping (Bool) -> Void) {
    queue.async { [weak self] in
      guard let self else { return }
      let ok = self.performPower(on: on)
      DispatchQueue.main.async { completion(ok) }
    }
  }

  /// 同步发送（仅用于退出/系统睡眠前的兜底恢复）：等排在前面的 DDC 操作结束后再发。
  func setPowerSynchronously(on: Bool) -> Bool {
    guard let symbols = loadSymbols() else { return false }
    return queue.sync { performPower(on: on, symbols: symbols) }
  }

  /// 读当前电源模式（0xD6 的当前值）；读不到返回 nil（很多显示器只写不读）。
  func readPower(completion: @escaping (UInt16?) -> Void) {
    queue.async { [weak self] in
      guard let self else { return }
      let value = self.performReadPower()
      DispatchQueue.main.async { completion(value) }
    }
  }

  // MARK: - 实现

  private func performPower(on: Bool) -> Bool {
    guard let symbols = loadSymbols() else { return false }
    return performPower(on: on, symbols: symbols)
  }

  private func performPower(on: Bool, symbols: Symbols) -> Bool {
    let services = externalServices(symbols).filter { hasEDID($0, symbols: symbols) }
    guard !services.isEmpty else {
      Logger.warning("ExternalDisplayDDC: 未找到带 EDID 的外接 DCPAVServiceProxy", module: "ExternalDisplay")
      return false
    }

    let packet = ExternalDisplayDDCPacket.powerPacket(on: on)
    let packetCount = UInt32(packet.count)
    var allSucceeded = true
    for service in services {
      var sent = false
      for attempt in 1...3 {
        let ret = packet.withUnsafeBytes { buffer in
          symbols.writeI2C(service, Self.chipAddress, Self.dataAddress,
                           buffer.baseAddress, packetCount)
        }
        if ret == KERN_SUCCESS {
          sent = true
          break
        }
        Logger.warning("ExternalDisplayDDC: 写 I²C 失败（第 \(attempt) 次，ret=\(ret)）", module: "ExternalDisplay")
        usleep(60_000)
      }
      if !sent { allSucceeded = false }
    }
    Logger.info("ExternalDisplayDDC: 电源指令 \(on ? "开" : "关") → \(allSucceeded ? "已写入" : "写入失败")（\(services.count) 路）", module: "ExternalDisplay")
    return allSucceeded
  }

  private func performReadPower() -> UInt16? {
    guard let symbols = loadSymbols() else { return nil }
    let services = externalServices(symbols).filter { hasEDID($0, symbols: symbols) }
    let packet = ExternalDisplayDDCPacket.getVCP(ExternalDisplayDDCPacket.powerControlCode)
    let packetCount = UInt32(packet.count)

    for service in services {
      for attempt in 1...3 {
        let writeRet = packet.withUnsafeBytes { buffer in
          symbols.writeI2C(service, Self.chipAddress, Self.dataAddress,
                           buffer.baseAddress, packetCount)
        }
        guard writeRet == KERN_SUCCESS else {
          usleep(60_000)
          continue
        }
        usleep(60_000)
        var reply = [UInt8](repeating: 0, count: 12)
        let replyCount = UInt32(reply.count)
        let readRet = reply.withUnsafeMutableBytes { buffer in
          symbols.readI2C(service, Self.chipAddress, 0x00,
                          buffer.baseAddress, replyCount)
        }
        if readRet == KERN_SUCCESS,
           let parsed = ExternalDisplayDDCPacket.parseReply(reply),
           parsed.code == ExternalDisplayDDCPacket.powerControlCode {
          return parsed.current
        }
        Logger.info("ExternalDisplayDDC: 读电源态失败（第 \(attempt) 次，readRet=\(readRet)）", module: "ExternalDisplay")
        usleep(50_000)
      }
    }
    return nil
  }

  // MARK: - I/O 基础设施

  private func loadSymbols() -> Symbols? {
    lock.lock()
    defer { lock.unlock() }
    if didLoad { return symbols }
    didLoad = true

    for path in Self.frameworkPaths {
      guard let handle = dlopen(path, RTLD_LAZY) else { continue }
      guard let create = dlsym(handle, "IOAVServiceCreateWithService"),
            let write = dlsym(handle, "IOAVServiceWriteI2C"),
            let read = dlsym(handle, "IOAVServiceReadI2C") else {
        dlclose(handle)
        continue
      }
      let loaded = Symbols(
        handle: handle,
        createWithService: unsafeBitCast(create, to: CreateWithServiceFn.self),
        writeI2C: unsafeBitCast(write, to: WriteI2CFn.self),
        readI2C: unsafeBitCast(read, to: ReadI2CFn.self)
      )
      symbols = loaded
      Logger.info("ExternalDisplayDDC: 已加载私有 I²C 桥 \(path)", module: "ExternalDisplay")
      return loaded
    }

    Logger.warning("ExternalDisplayDDC: 未找到 IOAVService 私有桥，硬件息屏不可用", module: "ExternalDisplay")
    return nil
  }

  private func externalServices(_ symbols: Symbols) -> [CFTypeRef] {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                       IOServiceMatching("DCPAVServiceProxy"),
                                       &iterator) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iterator) }

    var result: [CFTypeRef] = []
    var service = IOIteratorNext(iterator)
    while service != 0 {
      let location = IORegistryEntryCreateCFProperty(
        service, "Location" as CFString, kCFAllocatorDefault, 0
      )?.takeRetainedValue() as? String

      if location == "External",
         let avService = symbols.createWithService(kCFAllocatorDefault, service)?.takeRetainedValue() {
        result.append(avService)
      }
      IOObjectRelease(service)
      service = IOIteratorNext(iterator)
    }
    return result
  }

  /// 读 EDID 头（chip 0x50）验证这条 I²C 总线真的通；顺带满足 R7 的 ABI 探测。
  private func hasEDID(_ service: CFTypeRef, symbols: Symbols) -> Bool {
    var header = [UInt8](repeating: 0, count: 8)
    let headerCount = UInt32(header.count)
    let ret = header.withUnsafeMutableBytes { buffer in
      symbols.readI2C(service, 0x50, 0x00, buffer.baseAddress, headerCount)
    }
    guard ret == KERN_SUCCESS else { return false }
    return header[0] == 0x00 && header[1] == 0xFF && header[2] == 0xFF
      && header[3] == 0xFF && header[4] == 0xFF && header[5] == 0xFF
      && header[6] == 0xFF && header[7] == 0x00
  }
}
