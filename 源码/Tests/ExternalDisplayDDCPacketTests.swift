// Copyright 2026 Toolbox. All rights reserved.
//
// ExternalDisplayDDCPacketTests.swift
// 外接屏 DDC 封包纯逻辑门禁（DISPLAY-1）
//
// 这里钉死的是「显示器能认的字节序列」：长度字节、字节序、XOR 校验、开/关取值、
// 回包头与电流值偏移。错一位的后果不是编译失败，而是用户点了息屏屏幕毫无反应。

import Foundation

@main
struct ExternalDisplayDDCPacketTests {

  static func main() {
    testChecksum()
    testPowerPackets()
    testGetPacket()
    testParseReply()
    testParseRejectsGarbage()
    print("ExternalDisplayDDCPacketTests: 全部通过")
  }

  private static func testChecksum() {
    // 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0x10 = 0xAC（DDC 亮度读取的经典样本）
    let payload: [UInt8] = [0x82, 0x01, 0x10]
    precondition(ExternalDisplayDDCPacket.checksum(payload) == 0xAC,
                 "XOR 校验必须包含目的/源地址：got \(String(ExternalDisplayDDCPacket.checksum(payload), radix: 16))")
  }

  private static func testPowerPackets() {
    let on = ExternalDisplayDDCPacket.powerPacket(on: true)
    precondition(on == [0x84, 0x03, 0xD6, 0x00, 0x01, 0x6F],
                 "开机封包不符：got \(on.map { String(format: "%02X", $0) })")
    let off = ExternalDisplayDDCPacket.powerPacket(on: false)
    precondition(off == [0x84, 0x03, 0xD6, 0x00, 0x04, 0x6A],
                 "软关封包不符：got \(off.map { String(format: "%02X", $0) })")
    precondition(off[4] == 0x04, "必须用 0x04 软关，0x05 硬关会切链路")
    precondition(on != off, "开/关封包不得相同")
    // 校验和位置必须等于前五字节 XOR 后再异或地址
    for packet in [on, off] {
      let expected = ([0x6E, 0x51] + packet.dropLast()).reduce(0) { $0 ^ $1 }
      precondition(packet.last == expected, "校验和位置/内容不符")
    }
  }

  private static func testGetPacket() {
    let get = ExternalDisplayDDCPacket.getVCP(0xD6)
    precondition(get == [0x82, 0x01, 0xD6, 0x6A],
                 "Get VCP 封包不符：got \(get.map { String(format: "%02X", $0) })")
  }

  private static func testParseReply() {
    // 合法回包：电源 VCP，当前 0x04（软关），最大 0x05
    let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0xD6, 0x00, 0x00, 0x05, 0x00, 0x04, 0x00, 0x00]
    guard let parsed = ExternalDisplayDDCPacket.parseReply(reply) else {
      preconditionFailure("合法回包必须解析成功")
    }
    precondition(parsed.code == 0xD6)
    precondition(parsed.maximum == 5)
    precondition(parsed.current == 4)

    let onReply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0xD6, 0x00, 0x00, 0x05, 0x00, 0x01, 0x00, 0x00]
    precondition(ExternalDisplayDDCPacket.parseReply(onReply)?.current == 1)
  }

  private static func testParseRejectsGarbage() {
    precondition(ExternalDisplayDDCPacket.parseReply([]) == nil, "空回包必须拒绝")
    precondition(ExternalDisplayDDCPacket.parseReply([0x6E, 0x88, 0x02]) == nil, "短回包必须拒绝")
    let wrongHeader: [UInt8] = [0x51, 0x88, 0x02, 0x00, 0xD6, 0x00, 0x00, 0x05, 0x00, 0x04, 0x00]
    precondition(ExternalDisplayDDCPacket.parseReply(wrongHeader) == nil, "错误目的地址必须拒绝")
    let wrongLength: [UInt8] = [0x6E, 0x88, 0x04, 0x00, 0xD6, 0x00, 0x00, 0x05, 0x00, 0x04, 0x00]
    precondition(ExternalDisplayDDCPacket.parseReply(wrongLength) == nil, "错误长度必须拒绝")
    let noise: [UInt8] = [0x6E, 0x3F, 0xA5, 0x3F, 0x54, 0x8B, 0x00, 0xF0, 0x00, 0x00, 0xC0]
    precondition(ExternalDisplayDDCPacket.parseReply(noise) == nil, "总线噪声必须拒绝")
  }
}
