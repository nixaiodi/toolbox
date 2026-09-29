// mouse_matrix.swift — 外接鼠标操作 × 功耗 受控实测（只读，不改 Toolbox）
import Foundation
import Darwin

@main
struct MouseMatrix {
  static var tbPid: pid_t = 0

  static func rusageV6(pid: pid_t) -> (energy: Int64, instr: UInt64, cyc: UInt64, wkups: UInt64, idle: UInt64)? {
    var info = rusage_info_v6()
    guard withUnsafeMutablePointer(to: &info, { p -> Int32 in
      p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
    }) == 0 else { return nil }
    return (Int64(info.ri_energy_nj), UInt64(info.ri_instructions), UInt64(info.ri_cycles),
            UInt64(info.ri_interrupt_wkups), UInt64(info.ri_pkg_idle_wkups))
  }

  static func sample(_ label: String, seconds: Double) {
    let a = rusageV6(pid: tbPid)!
    let ia = rusageV6(pid: getpid())!
    Thread.sleep(forTimeInterval: seconds)
    let b = rusageV6(pid: tbPid)!
    let ib = rusageV6(pid: getpid())!
    let mW = Double(b.energy - a.energy) / 1_000_000.0 / seconds
    print(String(format: "[%@] %4.0fs  Toolbox: %7.4f mW  dInstr=%7.2fM  dCyc=%7.2fM  dWkups=%4llu  dPkgIdle=%4llu | Probe: %6.4f mW",
                 label, seconds, mW,
                 Double(b.instr - ia.instr)/1e6, Double(b.cyc - ia.cyc)/1e6,
                 b.wkups - a.wkups, b.idle - a.idle,
                 Double(ib.energy - ia.energy)/1e6/seconds))
  }

  static func main() {
    guard CommandLine.arguments.count > 1, let p = Int32(CommandLine.arguments[1]) else {
      print("usage: mouse_matrix <toolbox_pid>"); exit(1)
    }
    tbPid = p
    print("Toolbox PID=\(tbPid)  （每段 12 秒，请按提示操作）")
    sample("1静止基线", seconds: 12)
    print("   -> 请用外接鼠标【移动箭头】（不要点、不要滚）…")
    sample("2仅移动箭头", seconds: 12)
    print("   -> 请【单击/双击】几次（不要移动、不要滚）…")
    sample("3仅单击双击", seconds: 12)
    print("   -> 请【滑动滚轮】…")
    sample("4仅滑滚轮", seconds: 12)
    print("   -> 再测【移动箭头】（与2对照）…")
    sample("5移动箭头复测", seconds: 12)
    sample("6静止基线复测", seconds: 12)
  }
}
