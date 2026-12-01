import Foundation
import Darwin
import CoreGraphics

/// Live host conditions that explain a slow VM (PLAN.md §12b R9).
public struct HostLoad: Codable, Sendable {
    public var memoryFreePercent: Int?        // kern.memorystatus_level
    public var pressure: String               // normal | warning | critical
    public var swapUsed: ByteSize
    public var swapTotal: ByteSize
    public var lowPowerMode: Bool
    public var thermal: String                // nominal | fair | serious | critical

    public static func current() -> HostLoad {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        let free = sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 ? Int(level) : nil
        var p: Int32 = 0; size = MemoryLayout<Int32>.size
        _ = sysctlbyname("kern.memorystatus_vm_pressure_level", &p, &size, nil, 0)
        var swap = xsw_usage(); size = MemoryLayout<xsw_usage>.size
        _ = sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        return HostLoad(memoryFreePercent: free, pressure: p >= 4 ? "critical" : p >= 2 ? "warning" : "normal",
                        swapUsed: ByteSize(bytes: swap.xsu_used), swapTotal: ByteSize(bytes: swap.xsu_total),
                        lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled, thermal: thermal)
    }

    /// Things worth telling the user, worst first.
    public var warnings: [String] {
        var w: [String] = []
        if pressure != "normal" { w.append("host memory pressure is \(pressure): the VM will be slow; close apps or give the VM less memory") }
        if swapUsed.bytes >= 2 << 30 { w.append("host is using \(swapUsed) of swap") }
        if lowPowerMode { w.append("Low Power Mode is on: CPU is throttled") }
        if thermal == "serious" || thermal == "critical" { w.append("host is thermally throttled (\(thermal))") }
        return w
    }
}

/// CPU time of a process (for measuring how busy the VM is while idle).
public enum ProcessCPU {
    /// Total user+system CPU seconds, or nil if the process can't be read.
    public static func seconds(_ pid: pid_t) -> Double? {
        var info = proc_taskinfo()
        let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
        guard n == MemoryLayout<proc_taskinfo>.size else { return nil }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ticks = Double(info.pti_total_user + info.pti_total_system)
        return ticks * Double(tb.numer) / Double(tb.denom) / 1e9
    }

    /// Resident memory of a process.
    public static func resident(_ pid: pid_t) -> ByteSize? {
        var info = proc_taskinfo()
        let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
        guard n == MemoryLayout<proc_taskinfo>.size else { return nil }
        return ByteSize(bytes: info.pti_resident_size)
    }

    /// PIDs of the Virtualization XPC processes that run guests (one per running VM).
    public static func virtualMachinePIDs() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) * 2)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var out: [pid_t] = []
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(max(0, count))) where pid > 0 {
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
            let path = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if path.hasSuffix("/com.apple.Virtualization.VirtualMachine") { out.append(pid) }
        }
        return out
    }
}

/// The login session this process runs in.
public enum HostSession {
    /// True while the Mac's screen is locked. Saved VM sessions can't be resumed then: Virtualization.framework
    /// fails the restore with "permission denied" (seen on macOS 27.2), while saving still works.
    public static var isScreenLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? ((d["CGSSessionScreenIsLocked"] as? Int) == 1)
    }

    public static func lockedResumeError(_ name: String) -> VMacError {
        VMacError(.wrongState, "can't resume \(name) while this Mac is locked: macOS only restores a saved VM session when you're logged in and unlocked",
                  hint: "unlock the Mac and run it again (the saved session is kept), or `vmac start --discard-state` to boot fresh and lose it")
    }
}
