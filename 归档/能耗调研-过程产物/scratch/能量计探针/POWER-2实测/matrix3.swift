import Foundation
import Darwin

@main
struct M3 {
  static func ru(pid: pid_t) -> (Int64, UInt64, UInt64, UInt64)? {
    var info = rusage_info_v6()
    guard withUnsafeMutablePointer(to: &info, { p -> Int32 in
      p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
    }) == 0 else { return nil }
    return (Int64(info.ri_energy_nj), UInt64(info.ri_instructions), UInt64(info.ri_cycles), UInt64(info.ri_interrupt_wkups))
  }
  static func sample(_ l: String, s: Double, pid: pid_t) {
    let a = ru(pid: pid)!
    Thread.sleep(forTimeInterval: s)
    let b = ru(pid: pid)!
    print(String(format: "[%@] %6.4f mW  Δinstr=%6.2fM  Δcyc=%6.2fM  Δwkups=%3llu",
      l, Double(b.0 - a.0)/1e6/s, Double(b.1 - a.1)/1e6, Double(b.2 - a.2)/1e6, b.3-a.3))
  }
  static func main() {
    let pid = pid_t(Int32(CommandLine.arguments[1])!)
    print("=== A. 高频移动（模拟连续滑动箭头）×5 段，每段 10s ===")
    for i in 1...5 { sample("moveA\(i)", s: 10, pid: pid) }
    print("=== B. 完全静止 ×3 段 ===")
    for i in 1...3 { sample("idleB\(i)", s: 10, pid: pid) }
  }
}
