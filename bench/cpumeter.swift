import Foundation
import Darwin
// usage: cpumeter [--pid N] <cmd> [args…]
// prints: wall_s  cpu_s(exact: cmd + its descendants [+ pid N and its reaped children])  sysE_s  sysP_s
func ticks() -> [Double] {
  var n: natural_t = 0; var info: processor_info_array_t?; var cnt: mach_msg_type_number_t = 0
  host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, &info, &cnt)
  var out: [Double] = []
  for i in 0..<Int(n) { let b = Int(CPU_STATE_MAX) * i
    out.append(Double(info![b + Int(CPU_STATE_USER)] + info![b + Int(CPU_STATE_SYSTEM)] + info![b + Int(CPU_STATE_NICE)]) / 100.0) }
  vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(cnt) * 4)
  return out
}
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func pidCPU(_ pid: Int32) -> Double {
  var ri = rusage_info_v4()
  let r = withUnsafeMutablePointer(to: &ri) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
  guard r == 0 else { return 0 }
  let t = ri.ri_user_time + ri.ri_system_time + ri.ri_child_user_time + ri.ri_child_system_time
  return Double(t) * Double(tb.numer) / Double(tb.denom) / 1e9
}
var args = Array(CommandLine.arguments.dropFirst()); var pid: Int32? = nil
if args.first == "--pid" { pid = Int32(args[1]); args.removeFirst(2) }
let eCount = { var v: Int32 = 0; var s = 4; sysctlbyname("hw.perflevel1.logicalcpu", &v, &s, nil, 0); return Int(v) }()
let p0 = pid.map(pidCPU) ?? 0
let a = ticks(); let t0 = Date()
let p = Process(); p.executableURL = URL(fileURLWithPath: args[0]); p.arguments = Array(args.dropFirst())
p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
try! p.run(); p.waitUntilExit()
let wall = Date().timeIntervalSince(t0)
if pid != nil { Thread.sleep(forTimeInterval: 0.3) }   // let the app finish bookkeeping
let b = ticks()
var ru = rusage(); getrusage(RUSAGE_CHILDREN, &ru)
let kids = Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
let app = pid.map { pidCPU($0) - p0 } ?? 0
let d = zip(a, b).map { $1 - $0 }
print(String(format: "%.2f %.2f %.2f %.2f", wall, kids + app, d.prefix(eCount).reduce(0, +), d.dropFirst(eCount).reduce(0, +)))
