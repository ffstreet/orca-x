import Darwin

// libproc's list-all and rusage entry points are not exposed to Swift by SDKs older than
// macOS 14.4 (Xcode 15.3). Bind the symbols directly so the helper also builds on a
// macOS 12 host, where the packaged app needs it to attribute memory per process.
@_silgen_name("proc_listallpids")
private func orcaListAllPids(_ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32

@_silgen_name("proc_pid_rusage")
private func orcaPidRusage(_ pid: pid_t, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer?) -> Int32

// Prints "<pid> <phys_footprint bytes>" for every process this user may inspect.
func footprint(_ pid: pid_t) -> UInt64? {
  var info = rusage_info_v0()
  let rc = withUnsafeMutablePointer(to: &info) { pointer in
    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
      orcaPidRusage(pid, Int32(RUSAGE_INFO_V0), UnsafeMutableRawPointer($0))
    }
  }
  return rc == 0 ? info.ri_phys_footprint : nil
}

let capacity = Int(orcaListAllPids(nil, 0)) + 64
var pids = [pid_t](repeating: 0, count: max(capacity, 64))
let count = pids.withUnsafeMutableBytes { buffer in
  Int(orcaListAllPids(buffer.baseAddress, Int32(buffer.count)))
}
var output = ""
for pid in pids.prefix(max(count, 0)) where pid > 0 {
  if let bytes = footprint(pid) {
    output += "\(pid) \(bytes)\n"
  }
}
print(output, terminator: "")
