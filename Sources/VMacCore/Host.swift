import Foundation
import CoreGraphics
import Virtualization

/// Facts about the host machine that caps are computed from.
public struct HostInfo: Sendable {
    public var totalCores: Int
    public var performanceCores: Int
    public var memory: ByteSize
    public var osVersion: OperatingSystemVersion
    /// Largest native pixel size among attached screens, if any screen is attached.
    public var largestScreen: (width: Int, height: Int)?
    public var vzMaxCPU: Int
    public var vzMaxMemory: ByteSize

    public static func current() -> HostInfo {
        let p = ProcessInfo.processInfo
        return HostInfo(
            totalCores: p.activeProcessorCount,
            performanceCores: sysctlInt("hw.perflevel0.physicalcpu") ?? p.activeProcessorCount,
            memory: ByteSize(bytes: p.physicalMemory),
            osVersion: p.operatingSystemVersion,
            largestScreen: largestNativeScreen(),
            vzMaxCPU: VZVirtualMachineConfiguration.maximumAllowedCPUCount,
            vzMaxMemory: ByteSize(bytes: VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        )
    }

    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    public static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func largestNativeScreen() -> (width: Int, height: Int)? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return nil }
        var best: (Int, Int)?
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        for id in ids {
            guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { continue }
            for m in modes where (best == nil || m.pixelWidth * m.pixelHeight > best!.0 * best!.1) {
                best = (m.pixelWidth, m.pixelHeight)
            }
        }
        return best.map { (width: $0.0, height: $0.1) }
    }
}

/// Resource caps (PLAN.md §5). Soft caps can be lifted with an override; hard limits cannot.
public struct Caps: Sendable {
    public static let hostMemoryReserve = ByteSize.gib(2)
    public static let headlessMaxDisplay = (width: 6016, height: 3384)
    public static let maxRunningVMs = 2

    public var host: HostInfo
    /// Memory already promised to other running VMs.
    public var memoryInUse: ByteSize

    public init(host: HostInfo = .current(), memoryInUse: ByteSize = .init(bytes: 0)) {
        self.host = host; self.memoryInUse = memoryInUse
    }

    public var softMaxCPU: Int { max(1, host.totalCores - 1) }
    public var hardMaxCPU: Int { min(host.vzMaxCPU, host.totalCores) }

    public var softMaxMemory: ByteSize { host.memory - Self.hostMemoryReserve - memoryInUse }
    public var hardMaxMemory: ByteSize { host.vzMaxMemory - memoryInUse }

    public var softMaxDisplay: (width: Int, height: Int) { host.largestScreen ?? Self.headlessMaxDisplay }

    public struct Violation: Sendable, CustomStringConvertible {
        public var resource: String
        public var message: String
        public var overridable: Bool
        public var risk: String?
        public var description: String { message }
    }

    /// Returns problems with the requested resources. Overridden soft caps produce warnings instead.
    public func check(cpu: Int, memory: ByteSize, display: DisplaySpec,
                      minCPU: Int = 2, minMemory: ByteSize = .gib(4),
                      overrides: Overrides) -> (errors: [Violation], warnings: [String]) {
        var errors: [Violation] = []
        var warnings: [String] = []

        if cpu < minCPU {
            errors.append(.init(resource: "cpu", message: "cpu \(cpu) is below the macOS minimum of \(minCPU)", overridable: false))
        } else if cpu > hardMaxCPU {
            errors.append(.init(resource: "cpu", message: "cpu \(cpu) exceeds the hard limit of \(hardMaxCPU) (host cores)", overridable: false))
        } else if cpu > softMaxCPU {
            if overrides.cpu {
                warnings.append("cpu override: \(cpu) cores leaves the host none to itself; it may stutter under load")
            } else {
                errors.append(.init(resource: "cpu", message: "cpu \(cpu) exceeds the cap of \(softMaxCPU) (host cores − 1)",
                                    overridable: true, risk: "the host may stutter under load"))
            }
        } else if cpu > host.performanceCores {
            warnings.append("cpu \(cpu) is more than this Mac's \(host.performanceCores) performance cores; extra cores run on efficiency cores")
        }

        if memory < minMemory {
            errors.append(.init(resource: "memory", message: "memory \(memory) is below the macOS minimum of \(minMemory)", overridable: false))
        } else if memory > hardMaxMemory {
            errors.append(.init(resource: "memory", message: "memory \(memory) exceeds the hard limit of \(hardMaxMemory)"
                                + (memoryInUse.bytes > 0 ? " (host RAM minus \(memoryInUse) used by running VMs)" : " (host RAM)"),
                                overridable: false))
        } else if memory > softMaxMemory {
            if overrides.memory {
                warnings.append("memory override: \(memory) leaves the host under \(Self.hostMemoryReserve); expect heavy swapping")
            } else {
                errors.append(.init(resource: "memory", message: "memory \(memory) exceeds the cap of \(softMaxMemory) (host RAM − \(Self.hostMemoryReserve) reserve"
                                    + (memoryInUse.bytes > 0 ? " − \(memoryInUse) used by running VMs)" : ")"),
                                    overridable: true, risk: "the host may swap heavily"))
            }
        }

        let maxD = softMaxDisplay
        if display.width > maxD.width || display.height > maxD.height {
            if overrides.display {
                warnings.append("display override: \(display.width)x\(display.height) is larger than any attached screen; the guest may refuse it")
            } else {
                errors.append(.init(resource: "display", message: "display \(display.width)x\(display.height) exceeds the cap of \(maxD.width)x\(maxD.height)",
                                    overridable: true, risk: "the guest may not offer that mode"))
            }
        }
        if display.ppi < 72 || display.ppi > 400 {
            errors.append(.init(resource: "display", message: "ppi \(display.ppi) is outside 72–400", overridable: false))
        }
        return (errors, warnings)
    }

    /// Default CPU count for new VMs: half the cores, at least 2, at most the performance cores.
    public var defaultCPU: Int { max(2, min(host.performanceCores, host.totalCores / 2)) }
    /// Default memory for new VMs: 4G, or 8G on hosts with 24G or more.
    public var defaultMemory: ByteSize { host.memory >= .gib(24) ? .gib(8) : .gib(4) }
}

extension Caps.Violation {
    public var asError: VMacError {
        VMacError(.capExceeded, message,
                  hint: overridable ? "add --override \(resource) to allow it anyway (\(risk ?? "at your own risk"))" : nil)
    }
}
