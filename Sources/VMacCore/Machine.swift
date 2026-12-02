import Foundation
import Virtualization

/// Turns a VM folder + vmac.json into a VZVirtualMachineConfiguration.
public enum MachineBuilder {

    /// Creates platform identity files for a brand-new VM.
    public static func createPlatform(_ bundle: VMBundle, hardwareModel: VZMacHardwareModel) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: bundle.dotDir, withIntermediateDirectories: true)
        try hardwareModel.dataRepresentation.write(to: bundle.hardwareModelURL)
        try VZMacMachineIdentifier().dataRepresentation.write(to: bundle.machineIDURL)
        _ = try VZMacAuxiliaryStorage(creatingStorageAt: bundle.auxURL, hardwareModel: hardwareModel, options: [.allowOverwrite])
    }

    /// Gives a cloned VM its own identity (two VMs with one machine ID can't run together).
    public static func regenerateMachineID(_ bundle: VMBundle) throws {
        try VZMacMachineIdentifier().dataRepresentation.write(to: bundle.machineIDURL)
    }

    public static func platform(_ bundle: VMBundle) throws -> VZMacPlatformConfiguration {
        guard let hwData = try? Data(contentsOf: bundle.hardwareModelURL),
              let hw = VZMacHardwareModel(dataRepresentation: hwData) else {
            throw VMacError(.virtualization, "missing or invalid \(bundle.hardwareModelURL.lastPathComponent)")
        }
        guard hw.isSupported else {
            throw VMacError(.virtualization, "this VM's hardware model isn't supported on this Mac")
        }
        guard let idData = try? Data(contentsOf: bundle.machineIDURL),
              let id = VZMacMachineIdentifier(dataRepresentation: idData) else {
            throw VMacError(.virtualization, "missing or invalid \(bundle.machineIDURL.lastPathComponent)")
        }
        let p = VZMacPlatformConfiguration()
        p.hardwareModel = hw
        p.machineIdentifier = id
        p.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundle.auxURL)
        return p
    }

    /// Creates an empty sparse disk image (only written blocks use space on APFS).
    public static func createSparseDisk(at url: URL, size: ByteSize) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fm.createFile(atPath: url.path, contents: nil) else { throw VMacError(.io, "cannot create \(url.path)") }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.truncate(atOffset: size.bytes)
        _ = try? Shell.run("/usr/bin/tmutil", ["addexclusion", url.path])
    }

    public static func build(_ bundle: VMBundle, config cfg: VMConfig, drives: [Drive], router: NetRouter? = nil) throws -> VZVirtualMachineConfiguration {
        let c = VZVirtualMachineConfiguration()
        c.platform = try platform(bundle)
        c.bootLoader = VZMacOSBootLoader()
        c.cpuCount = cfg.cpu
        c.memorySize = cfg.memory.bytes

        // Graphics: the paravirtualized Apple GPU (Metal inside the guest). One display max.
        if cfg.graphics == .metal {
            let g = VZMacGraphicsDeviceConfiguration()
            g.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: cfg.display.width,
                                                            heightInPixels: cfg.display.height,
                                                            pixelsPerInch: cfg.display.ppi)]
            c.graphicsDevices = [g]
        }

        // Disks: boot first, then data disks (each may live on a different drive).
        var disks: [VZStorageDeviceConfiguration] = []
        for spec in [cfg.storage.boot] + cfg.storage.data {
            let url = try bundle.resolve(spec, drives: drives)
            try DiskGrow.recoverIfInterrupted(url)   // a `vmac disk grow` that crashed halfway: put the original back
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw VMacError(.storage, "disk image missing: \(url.path)")
            }
            let att = try VZDiskImageStorageDeviceAttachment(
                url: url, readOnly: spec.readOnly,
                cachingMode: cfg.storage.caching.vz, synchronizationMode: cfg.storage.sync.vz)
            disks.append(VZVirtioBlockDeviceConfiguration(attachment: att))
        }
        c.storageDevices = disks

        // Network.
        switch cfg.network.mode {
        case .vmac:
            guard let router else { throw VMacError(.usage, "network mode vmac needs its router (build the VM with VMRunner(bundle:config:drives:))") }
            let n = VZVirtioNetworkDeviceConfiguration()
            n.attachment = router.attachment
            if let mac = VZMACAddress(string: cfg.network.mac) { n.macAddress = mac }
            c.networkDevices = [n]
        case .nat:
            let n = VZVirtioNetworkDeviceConfiguration()
            n.attachment = VZNATNetworkDeviceAttachment()
            if let mac = VZMACAddress(string: cfg.network.mac) { n.macAddress = mac }
            c.networkDevices = [n]
        case .none:
            c.networkDevices = []
        case .bridged:
            guard let ifName = cfg.network.bridgeInterface,
                  let iface = VZBridgedNetworkInterface.networkInterfaces.first(where: { $0.identifier == ifName }) else {
                throw VMacError(.usage, "bridged networking is unavailable",
                                hint: "it needs Apple's restricted com.apple.vm.networking entitlement; use network mode nat or none")
            }
            let n = VZVirtioNetworkDeviceConfiguration()
            n.attachment = VZBridgedNetworkDeviceAttachment(interface: iface)
            if let mac = VZMACAddress(string: cfg.network.mac) { n.macAddress = mac }
            c.networkDevices = [n]
        }

        // Input: keyboard plus trackpad (gestures) and an absolute pointer (exact clicks).
        c.keyboards = [cfg.keyboard == .mac ? VZMacKeyboardConfiguration() : VZUSBKeyboardConfiguration()]
        var pointers: [VZPointingDeviceConfiguration] = []
        for p in cfg.pointer {
            switch p {
            case .trackpad: pointers.append(VZMacTrackpadConfiguration())
            case .absolute: pointers.append(VZUSBScreenCoordinatePointingDeviceConfiguration())
            }
        }
        c.pointingDevices = pointers

        // Audio.
        if cfg.audio.output || cfg.audio.input {
            let snd = VZVirtioSoundDeviceConfiguration()
            var streams: [VZVirtioSoundDeviceStreamConfiguration] = []
            if cfg.audio.output {
                let o = VZVirtioSoundDeviceOutputStreamConfiguration()
                o.sink = VZHostAudioOutputStreamSink()
                streams.append(o)
            }
            if cfg.audio.input {
                let i = VZVirtioSoundDeviceInputStreamConfiguration()
                i.source = VZHostAudioInputStreamSource()
                streams.append(i)
            }
            snd.streams = streams
            c.audioDevices = [snd]
        }

        // Shared folders: opt-in, auto-mounted at /Volumes/My Shared Files in the guest.
        if !cfg.shares.isEmpty {
            let fs = VZVirtioFileSystemDeviceConfiguration(tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
            fs.share = try directoryShare(cfg.shares)
            c.directorySharingDevices = [fs]
        }

        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        c.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        c.socketDevices = [VZVirtioSocketDeviceConfiguration()]   // vsock for vmac-agent

        do { try c.validate() } catch {
            throw VMacError(.virtualization, "invalid VM configuration: \(error.localizedDescription)")
        }
        return c
    }

    /// The shared folders as one share (the guest sees each as a folder under /Volumes/My Shared Files).
    /// Also used to change them on a running VM.
    public static func directoryShare(_ shares: [ShareSpec]) throws -> VZMultipleDirectoryShare {
        var dirs: [String: VZSharedDirectory] = [:]
        for s in shares {
            let url = URL(fileURLWithPath: Paths.expandTilde(s.host))
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                throw VMacError(.usage, "shared folder doesn't exist: \(url.path)")
            }
            dirs[s.name] = VZSharedDirectory(url: url, readOnly: s.readOnly)
        }
        return VZMultipleDirectoryShare(directories: dirs)
    }

    /// A random locally administered unicast MAC (VZ's own generator does this too).
    public static func randomMAC() -> String { VZMACAddress.randomLocallyAdministered().string }
}

extension DiskCachingMode {
    var vz: VZDiskImageCachingMode {
        switch self { case .auto: .automatic; case .cached: .cached; case .uncached: .uncached }
    }
}

extension DiskSyncMode {
    var vz: VZDiskImageSynchronizationMode {
        switch self { case .full: .full; case .fsync: .fsync; case .none: .none }
    }
}
