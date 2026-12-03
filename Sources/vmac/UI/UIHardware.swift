import AppKit
import SwiftUI
import VMacCore

/// The Hardware tab's subsections, picked from the icon bar at its top.
enum HardwarePane: String, CaseIterable, Identifiable {
    case compute, display, storage, network, devices
    var id: String { rawValue }

    var title: String {
        switch self {
        case .compute: "CPU & Memory"
        case .display: "Display"
        case .storage: "Storage"
        case .network: "Network"
        case .devices: "Sound & Input"
        }
    }

    var symbol: String {
        switch self {
        case .compute: "cpu"
        case .display: "display"
        case .storage: "internaldrive"
        case .network: "network"
        case .devices: "keyboard"
        }
    }

    var help: String {
        switch self {
        case .compute: "Processor cores and memory"
        case .display: "Resolution, density and graphics"
        case .storage: "Disks, the drives new disks go on, and disk caching"
        case .network: "Network mode and what the VM may reach"
        case .devices: "Sound, keyboard and pointer"
        }
    }

    /// Whether a setting (dotted path in vmac.json) is edited in this pane.
    func owns(_ key: String) -> Bool {
        let roots: [String] = switch self {
        case .compute: ["cpu", "memory", "overrides.cpu", "overrides.memory"]
        case .display: ["display", "graphics", "overrides.display"]
        case .storage: ["storage"]
        case .network: ["network"]
        case .devices: ["audio", "keyboard", "pointer"]
        }
        return roots.contains { key == $0 || key.hasPrefix($0 + ".") }
    }
}

struct HardwareTab: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library

    var body: some View {
        @Bindable var library = library
        VStack(spacing: 0) {
            PaneBar(selection: $library.hardwarePane, edited: { p in vm.changedKeys.contains(where: p.owns) })
            switch library.hardwarePane {
            case .compute: ComputePane(vm: vm)
            case .display: DisplayPane(vm: vm)
            case .storage: StoragePane(vm: vm)
            case .network: NetworkPane(vm: vm)
            case .devices: DevicesPane(vm: vm)
            }
        }
    }
}

/// A row of icon buttons that switches between a tab's subsections. A dot marks one with unsaved changes.
struct PaneBar: View {
    @Binding var selection: HardwarePane
    let edited: (HardwarePane) -> Bool

    var body: some View {
        HStack(spacing: 2) {
            ForEach(HardwarePane.allCases) { p in
                let on = p == selection
                Button { selection = p } label: {
                    VStack(spacing: 3) {
                        Image(systemName: p.symbol).font(.system(size: 16, weight: .medium)).frame(height: 20)
                        Text(p.title).font(.caption).lineLimit(1)
                    }
                    .frame(width: 100, height: 48)
                    .foregroundStyle(on ? Color.accentColor : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? Color.accentColor.opacity(0.14) : .clear))
                    .overlay(alignment: .topTrailing) {
                        if edited(p) {
                            Circle().fill(Color.orange).frame(width: 6, height: 6).padding(.top, 6).padding(.trailing, 22)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(p.help + (edited(p) ? " (unsaved changes)" : ""))
                .accessibilityLabel(p.title + (edited(p) ? ", edited" : ""))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.top, 8)
        .animation(.easeOut(duration: 0.15), value: selection)
    }
}

// MARK: CPU & memory

struct ComputePane: View {
    @Bindable var vm: VMItem

    var body: some View {
        let caps = vm.caps
        Form {
            Section("Processor") {
                LabeledContent {
                    HStack {
                        Slider(value: Binding(get: { Double(vm.draft.cpu) }, set: { vm.draft.cpu = Int($0.rounded()) }),
                               in: 2...Double(max(3, caps.hardMaxCPU)), step: 1)
                        Text("\(vm.draft.cpu) cores").monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                } label: { SettingLabel("CPU", key: "cpu", vm: vm) }
                if vm.draft.cpu > caps.softMaxCPU {
                    OverrideRow(on: $vm.draft.overrides.cpu, limit: "\(caps.softMaxCPU) cores", risk: "The Mac may stutter under load.")
                }
            }
            Section("Memory") {
                let lo = 4.0, hi = max(5.0, caps.hardMaxMemory.gibValue.rounded(.down))
                LabeledContent {
                    HStack {
                        Slider(value: Binding(get: { min(hi, max(lo, vm.draft.memory.gibValue)) },
                                              set: { vm.draft.memory = .gib(UInt64($0.rounded())) }),
                               in: lo...hi, step: 1)
                        Text(vm.draft.memory.description).monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                } label: { SettingLabel("Memory", key: "memory", vm: vm) }
                if vm.draft.memory > caps.softMaxMemory {
                    OverrideRow(on: $vm.draft.overrides.memory, limit: caps.softMaxMemory.description, risk: "The Mac may swap heavily.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: display

struct DisplayPreset: Identifiable, Hashable {
    var id: String
    var name: String
    var width: Int, height: Int, ppi: Int

    @MainActor static var all: [DisplayPreset] {
        var p = [
            DisplayPreset(id: "agent", name: "1440 × 900", width: 1440, height: 900, ppi: 100),
            DisplayPreset(id: "1920", name: "1920 × 1200 HiDPI", width: 1920, height: 1200, ppi: 144),
            DisplayPreset(id: "2560", name: "2560 × 1600 HiDPI", width: 2560, height: 1600, ppi: 144),
        ]
        if let s = matchScreen { p.append(s) }
        return p
    }

    /// The screen this window is on: its native pixels and real density.
    @MainActor static var matchScreen: DisplayPreset? {
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main,
              let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
        let w = Int(screen.frame.width * screen.backingScaleFactor), h = Int(screen.frame.height * screen.backingScaleFactor)
        let mm = CGDisplayScreenSize(n)
        var ppi = screen.backingScaleFactor >= 2 ? 144 : 100
        if mm.width > 0 { ppi = min(400, max(72, Int((Double(CGDisplayPixelsWide(n)) * screen.backingScaleFactor / (mm.width / 25.4)).rounded()))) }
        return DisplayPreset(id: "screen", name: "This screen", width: w, height: h, ppi: ppi)
    }
}

struct DisplayPane: View {
    @Bindable var vm: VMItem

    var body: some View {
        let caps = vm.caps
        Form {
            Section("Resolution") {
                LabeledContent {
                    Picker("", selection: Binding(get: { presetID }, set: { applyPreset($0) })) {
                        ForEach(DisplayPreset.all) { Text($0.name).tag($0.id) }
                        Text("Custom").tag("custom")
                    }
                    .labelsHidden()
                } label: { SettingLabel("Size", key: "display", vm: vm) }
                HStack {
                    TextField("Width", value: $vm.draft.display.width, format: .number.grouping(.never)).frame(width: 80)
                    Text("×")
                    TextField("Height", value: $vm.draft.display.height, format: .number.grouping(.never)).frame(width: 80)
                    Text("at")
                    TextField("PPI", value: $vm.draft.display.ppi, format: .number).frame(width: 60)
                    Text("ppi").foregroundStyle(.secondary)
                    Spacer()
                }
                .labelsHidden()
                if vm.draft.display.width > caps.softMaxDisplay.width || vm.draft.display.height > caps.softMaxDisplay.height {
                    OverrideRow(on: $vm.draft.overrides.display, limit: "\(caps.softMaxDisplay.width) × \(caps.softMaxDisplay.height)",
                                risk: "The guest may not offer that mode.")
                }
                Toggle(isOn: $vm.draft.display.autoResize) { SettingLabel("Fit to window", key: "display.autoResize", vm: vm) }
            }
            Section {
                Picker(selection: $vm.draft.graphics) {
                    Text("Metal").tag(GraphicsMode.metal)
                    Text("None").tag(GraphicsMode.none)
                } label: {
                    SettingLabel("Graphics", key: "graphics", vm: vm,
                                 note: vm.draft.graphics == .metal ? "Uses the Mac's GPU." : "No screen: for SSH and agents only.")
                }
            }
        }
        .formStyle(.grouped)
    }

    var presetID: String {
        let d = vm.draft.display
        return DisplayPreset.all.first { $0.width == d.width && $0.height == d.height && $0.ppi == d.ppi }?.id ?? "custom"
    }

    func applyPreset(_ id: String) {
        guard let p = DisplayPreset.all.first(where: { $0.id == id }) else { return }
        vm.draft.display.width = p.width
        vm.draft.display.height = p.height
        vm.draft.display.ppi = p.ppi
    }
}

// MARK: storage

struct StoragePane: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library
    @State private var confirmMove: String?
    @State private var addingDisk = false
    @State private var growing: GrowTarget?
    @State private var confirmRemoveDisk: String?

    struct GrowTarget: Identifiable { var id: String { name }; let name: String; let disk: DiskSpec; let drive: Drive? }

    var body: some View {
        Form {
            Section("Disks") {
                let labels = vm.saved.storage.guestLabels
                ForEach(Array(([vm.saved.storage.boot] + vm.saved.storage.data).enumerated()), id: \.offset) { i, d in
                    let name = i == 0 ? "boot" : "data-\(i)"
                    DiskRow(role: i == 0 ? "Boot disk" : labels[i - 1], detail: i == 0 ? nil : "data-\(i) · ~/Storage\(i == 1 ? "" : " \(i)")",
                            disk: d, vm: vm, drives: library.drives,
                            onGrow: { drive in growing = GrowTarget(name: name, disk: d, drive: drive) },
                            onRemove: i == 0 ? nil : { confirmRemoveDisk = name })
                }
                if !vm.pendingGuestSteps.isEmpty {
                    Label("At its next start the guest will \(vm.pendingGuestSteps.joined(separator: ", ")).", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Add Data Disk…") { addingDisk = true }.disabled(!vm.canEditDisks)
                    Menu("Move Disks To…") {
                        ForEach(moveTargets, id: \.volumeUUID) { d in
                            Button("\(d.name) — \(d.kindLabel), \(d.usable.description) usable") { confirmMove = d.name }
                        }
                    }
                    .fixedSize()
                    .disabled(!vm.canEditDisks || moveTargets.isEmpty)
                    Spacer()
                    if !vm.canEditDisks { Text(vm.state == .suspended ? "Shut down to edit disks" : "Stop to edit disks").font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section {
                DriveRankList(refs: $vm.draft.storage.drives, custom: $vm.draft.storage.customDrives,
                              drives: library.drives, automatic: library.poolOrder)
            } header: {
                SettingLabel("Drive priority", key: "storage.drives", vm: vm)
            }
            Section("Disk I/O") {
                Picker(selection: $vm.draft.storage.sync) {
                    Text("Full").tag(DiskSyncMode.full)
                    Text("fsync").tag(DiskSyncMode.fsync)
                    Text("None").tag(DiskSyncMode.none)
                } label: {
                    SettingLabel("Sync", key: "storage.sync", vm: vm, note: syncNote, noteTint: vm.draft.storage.sync == .none ? .orange : .secondary)
                }
                Picker(selection: $vm.draft.storage.caching) {
                    Text("Automatic").tag(DiskCachingMode.auto)
                    Text("Cached").tag(DiskCachingMode.cached)
                    Text("Uncached").tag(DiskCachingMode.uncached)
                } label: {
                    SettingLabel("Caching", key: "storage.caching", vm: vm,
                                 note: vm.draft.storage.caching == .cached ? "This Mac caches the disks in its memory." : nil)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $addingDisk) { AddDiskSheet(vm: vm, drives: library.drives) }
        .sheet(item: $growing) { GrowDiskSheet(vm: vm, name: $0.name, disk: $0.disk, drive: $0.drive) }
        .confirmationDialog("Remove \(confirmRemoveDisk ?? "")?", isPresented: Binding(get: { confirmRemoveDisk != nil }, set: { if !$0 { confirmRemoveDisk = nil } })) {
            Button("Remove and Delete", role: .destructive) { if let d = confirmRemoveDisk { vm.removeDisk(d) } }
        } message: { Text("The disk image and its snapshots are deleted. Everything on it is lost.") }
        .confirmationDialog("Move disks to \(confirmMove ?? "")?", isPresented: Binding(get: { confirmMove != nil }, set: { if !$0 { confirmMove = nil } })) {
            Button("Move") { if let d = confirmMove { vm.moveDisks(to: d) } }
        } message: { Text("The disks and their snapshots are copied, verified, then the old copies are removed. This can take a while.") }
    }

    var syncNote: String {
        switch vm.draft.storage.sync {
        case .full: "Safest: every write reaches the drive."
        case .fsync: "Faster on external drives."
        case .none: "Fastest, but a crash can lose recent writes."
        }
    }

    var moveTargets: [Drive] {
        let current = (try? vm.bundle.resolve(vm.saved.storage.boot, drives: library.drives)).flatMap { DriveScanner.drive(containing: $0, in: library.drives) }
        return library.drives.filter { $0.eligibility() == .vmDisks && $0.volumeUUID != current?.volumeUUID }
    }
}

struct DiskRow: View {
    let role: String
    var detail: String?
    let disk: DiskSpec
    let vm: VMItem
    let drives: [Drive]
    var onGrow: ((Drive?) -> Void)?
    var onRemove: (() -> Void)?

    var body: some View {
        let url = try? vm.bundle.resolve(disk, drives: drives)
        let drive = url.flatMap { DriveScanner.drive(containing: $0, in: drives) }
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                if let u = url {
                    Text("\(DiskMover.allocated(u).description) used of \(disk.size.description)").monospacedDigit()
                    Text(drive.map { "\($0.name) · \($0.kindLabel)" } ?? Paths.tildify(u.path)).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("drive \(disk.drive) isn't connected").foregroundStyle(.red)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "internaldrive")
                VStack(alignment: .leading, spacing: 1) {
                    Text(role)
                    if let d = detail { Text(d).font(.caption).foregroundStyle(.secondary) }
                }
                if onGrow != nil || onRemove != nil {
                    Menu {
                        if let g = onGrow { Button("Grow…") { g(drive) } }
                        if let r = onRemove { Button("Remove…", role: .destructive) { r() } }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(!vm.canEditDisks || url == nil)
                    .help(vm.canEditDisks ? "Grow or remove this disk" : "Stop the VM to change its disks")
                }
            }
        }
    }
}

// MARK: network

struct NetworkPane: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section("Connection") {
                Picker(selection: $vm.draft.network.mode) {
                    Text("vmac router").tag(NetworkMode.vmac)
                    Text("NAT").tag(NetworkMode.nat)
                    Text("None").tag(NetworkMode.none)
                } label: {
                    SettingLabel("Mode", key: "network.mode", vm: vm, note: modeNote, noteTint: vm.draft.network.mode == .none ? .orange : .secondary)
                }
                LabeledContent { TextField("", text: $vm.draft.network.mac).font(.body.monospaced()) }
                    label: { SettingLabel("MAC address", key: "network.mac", vm: vm) }
            }
            if vm.draft.network.mode == .vmac {
                Section {
                    Toggle("Internet", isOn: netKeyword("internet", allowedByDefault: true))
                    Toggle("This Mac (host.vmac.internal)", isOn: netKeyword("host", allowedByDefault: false))
                    Toggle("Local network", isOn: netKeyword("lan", allowedByDefault: false))
                    LabeledContent("Allow") {
                        TextField("", text: netList(\.allow), prompt: Text("github.com, 192.168.1.20"))
                    }
                    LabeledContent("Block") {
                        TextField("", text: netList(\.block), prompt: Text("example.com, 1.2.3.0/24"))
                    }
                } header: { SettingLabel("Access", key: "network.allow", vm: vm) }
                Section {
                    LabeledContent {
                        TextField("", text: netList(\.forward, keywords: false), prompt: Text("8080:80"))
                    } label: {
                        Text("Ports")
                        InfoNote("8080:80 sends this Mac's port 8080 to the VM's port 80.")
                    }
                    Toggle(isOn: $vm.draft.network.log) { SettingLabel("Traffic log", key: "network.log", vm: vm) }
                } header: { Text("Forwarding") }
            }
        }
        .formStyle(.grouped)
    }

    var modeNote: String? {
        switch vm.draft.network.mode {
        case .vmac: "Internet only, unless the rules below allow more."
        case .nat: "Shares this Mac's connection; can reach this Mac and your LAN."
        case .none: "No network, so no SSH, exec, cp or macOS settings."
        case .bridged: nil
        }
    }

    /// host / lan / internet as toggles over the allow and block lists.
    func netKeyword(_ k: String, allowedByDefault: Bool) -> Binding<Bool> {
        Binding(get: {
            allowedByDefault ? !vm.draft.network.block.contains(k) : vm.draft.network.allow.contains(k)
        }, set: { on in
            vm.draft.network.allow.removeAll { $0 == k }
            vm.draft.network.block.removeAll { $0 == k }
            if on != allowedByDefault { on ? vm.draft.network.allow.append(k) : vm.draft.network.block.append(k) }
        })
    }

    /// A list (without the keywords the toggles handle) as comma-separated text.
    func netList(_ path: WritableKeyPath<NetworkSpec, [String]>, keywords: Bool = true) -> Binding<String> {
        let kw: Set<String> = keywords ? ["internet", "host", "lan"] : []
        return Binding(get: {
            vm.draft.network[keyPath: path].filter { !kw.contains($0) }.joined(separator: ", ")
        }, set: { text in
            let kept = vm.draft.network[keyPath: path].filter { kw.contains($0) }
            let items = text.split(whereSeparator: { $0 == "," || $0 == " " }).map { String($0) }.filter { !$0.isEmpty }
            vm.draft.network[keyPath: path] = kept + items.filter { !kw.contains($0.lowercased()) }
        })
    }
}

// MARK: sound & input

struct DevicesPane: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section("Sound") {
                Toggle(isOn: $vm.draft.audio.output) { SettingLabel("Speakers", key: "audio.output", vm: vm) }
                Toggle(isOn: $vm.draft.audio.input) { SettingLabel("Microphone", key: "audio.input", vm: vm) }
            }
            Section("Input") {
                Picker(selection: $vm.draft.keyboard) {
                    Text("Mac").tag(KeyboardKind.mac); Text("USB").tag(KeyboardKind.usb)
                } label: { SettingLabel("Keyboard", key: "keyboard", vm: vm) }
                Toggle(isOn: Binding(get: { vm.draft.pointer.contains(.trackpad) }, set: { setPointer(.trackpad, $0) })) {
                    SettingLabel("Trackpad", key: "pointer", vm: vm)
                }
                Toggle(isOn: Binding(get: { vm.draft.pointer.contains(.absolute) }, set: { setPointer(.absolute, $0) })) {
                    Text("Absolute pointer")
                    if !vm.draft.pointer.contains(.absolute) { InfoNote("Agents need it.", tint: .orange) }
                }
            }
        }
        .formStyle(.grouped)
    }

    func setPointer(_ k: PointerKind, _ on: Bool) {
        if on { if !vm.draft.pointer.contains(k) { vm.draft.pointer.append(k) } }
        else if vm.draft.pointer.count > 1 { vm.draft.pointer.removeAll { $0 == k } }
    }
}
