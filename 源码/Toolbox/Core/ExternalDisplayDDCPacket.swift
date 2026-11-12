// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplayDDCPacket.swift
// 外接屏 DDC/CI 电源指令封包（纯逻辑，门禁 ExternalDisplayDDCPacketTests 钉死）
//
// DDC/CI 走 I²C：chip address 0x37，data address 0x51。IOAVService 会在数据前
// 自动补源地址 0x51，所以这里只构造「地址之后」的载荷：
//   Set VCP: 0x84 0x03 <vcp> <hi> <lo> <xor>
//   Get VCP: 0x82 0x01 <vcp> <xor>
//   XOR = 0x6E（目的地址）^ 0x51（源地址）^ 载荷全部数据字节
// 电源控制 VCP 0xD6：0x01=开，0x04=软关（DPMS off，链路保留），0x05=硬关。
// 软关优先：显示器仍能响应后续的点亮指令，不会因拔链路而只能按电源键。

import Foundation

/// DDC/CI 电源指令的纯逻辑封包器（无 I/O、无副作用）
enum ExternalDisplayDDCPacket {

  /// DDC/CI 目的地址（主机）
  static let destinationAddress: UInt8 = 0x6E
  /// DDC/CI 源地址（显示器）
  static let sourceAddress: UInt8 = 0x51
  /// VCP 0xD6 = 电源模式
  static let powerControlCode: UInt8 = 0xD6
  /// 电源开
  static let powerOnValue: UInt16 = 0x0001
  /// 电源软关（DPMS Off，保留 DDC 链路）
  static let powerOffValue: UInt16 = 0x0004

  /// XOR 校验：目的地址 ^ 源地址 ^ 载荷
  static func checksum(_ payload: [UInt8]) -> UInt8 {
    ([destinationAddress, sourceAddress] + payload).reduce(0) { $0 ^ $1 }
  }

  /// 构造 Set VCP 指令（返回的数组直接交给 IOAVServiceWriteI2C）
  static func setVCP(_ code: UInt8, value: UInt16) -> [UInt8] {
    var payload: [UInt8] = [
      0x84, 0x03, code,
      UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
    ]
    payload.append(checksum(payload))
    return payload
  }

  /// 构造 Get VCP 指令
  static func getVCP(_ code: UInt8) -> [UInt8] {
    var payload: [UInt8] = [0x82, 0x01, code]
    payload.append(checksum(payload))
    return payload
  }

  /// 电源指令快捷入口
  static func powerPacket(on: Bool) -> [UInt8] {
    setVCP(powerControlCode, value: on ? powerOnValue : powerOffValue)
  }

  /// Get VCP 回包解析结果
  struct VCPReply: Equatable {
    let code: UInt8
    let current: UInt16
    let maximum: UInt16
  }

  /// 解析 Get VCP 回包：6E 88 02 00 <vcp> <type> <maxHi> <maxLo> <curHi> <curLo> <xor>
  /// 显示器回包可能夹带总线噪声，头/长度/VCP 任一不符即判无效（宁可重试不误判）。
  static func parseReply(_ bytes: [UInt8]) -> VCPReply? {
    guard bytes.count >= 11 else { return nil }
    guard bytes[0] == destinationAddress else { return nil }
    guard bytes[1] == 0x88 else { return nil }
    guard bytes[2] == 0x02, bytes[3] == 0x00 else { return nil }
    let code = bytes[4]
    let maximum = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
    let current = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
    return VCPReply(code: code, current: current, maximum: maximum)
  }
}
