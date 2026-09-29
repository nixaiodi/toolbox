// energy_probe.swift — 自测能量计：验证本机能在无 root 情况下拿到哪些能量/唤醒指标
// 编译：swiftc -O -o /tmp/energy_probe energy_probe.swift && /tmp/energy_probe

import Foundation
import Darwin

func taskPowerInfo() -> (interrupt: UInt64, idle: UInt64)? {
  var info = task_power_info_data_t()
  var count = mach_msg_type_number_t(MemoryLayout<task_power_info_data_t>.size / MemoryLayout<natural_t>.size)
  let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
      task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO), intPtr, &count)
    }
  }
  guard kr == KERN_SUCCESS else { return nil }
  return (info.task_interrupt_wakeups, info.task_platform_idle_wakeups)
}

func rusageV4() -> (energy_nj: UInt64, pkgIdle: UInt64, interruptWkups: UInt64, instr: UInt64, cycles: UInt64)? {
  var info = rusage_info_v4()
  let kr = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
    ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rp in
      proc_pid_rusage(getpid(), RUSAGE_INFO_V4, rp)
    }
  }
  guard kr == 0 else { return nil }
  return (0, info.ri_pkg_idle_wkups, info.ri_interrupt_wkups, info.ri_instructions, info.ri_cycles)
}

func rusageV6() -> (energy_nj: UInt64, penergy_nj: UInt64, pkgIdle: UInt64, interruptWkups: UInt64, instr: UInt64, cycles: UInt64, runnable: UInt64)? {
  var info = rusage_info_v6()
  let kr = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
    ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rp in
      proc_pid_rusage(getpid(), RUSAGE_INFO_V6, rp)
    }
  }
  guard kr == 0 else { return nil }
  return (info.ri_energy_nj, info.ri_penergy_nj, info.ri_pkg_idle_wkups,
          info.ri_interrupt_wkups, info.ri_instructions, info.ri_cycles, info.ri_runnable_time)
}
