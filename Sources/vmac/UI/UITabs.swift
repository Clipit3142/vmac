import AppKit
import SwiftUI
import VMacCore

// MARK: overview

struct OverviewTab: View {
    @Bindable var vm: VMItem
    @State private var copied: String?

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 16) {
                    Thumbnail(image: vm.thumbnail, state: vm.state)
                        .frame(width: 320, height: 200)
                        .onTapGesture(count: 2) { if vm.isRunning { vm.showWindow() } }
                        .help(vm.isRunning ? "Live view (double-click to open the window)" : "")
                    VStack(alignment: .leading, spacing: 6) {
                        StateLabel(state: vm.state).font(.title3)
                        if let l = vm.live {
                            Text("\(l.mode) · input \(l.inputMode)\(l.restoredFromSuspend ? " · resumed" : "")").foregroundStyle(.secondary)
                            Text("up \(Self.uptime(l.startedAt))").foregroundStyle(.secondary)
                            if let r = l.pausedReason { Text("paused: \(r)").foregroundStyle(.orange) }
                        }
                        if vm.state == .suspended {
                            Text("The saved session resumes with apps still open.").foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(verbatim: "\(vm.saved.cpu) CPU · \(vm.saved.memory) memory · \(vm.saved.display.width)×\(vm.saved.display.height)")
                        Text("profile \(vm.saved.performance.profile.rawValue) · stop = \(vm.saved.performance.stopAction.rawValue)")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            Section("Guest") {
                LabeledContent("macOS", value: [vm.saved.macos.version, vm.saved.macos.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ").nonEmpty ?? "—")
                LabeledContent("IP address", value: vm.live?.ip ?? "—")
                LabeledContent("User", value: vm.saved.user.username)
                LabeledContent("Password") {
                    Button(copied == "pw" ? "Copied" : "Copy Password") { copy(vm.password ?? "", tag: "pw") }
                        .disabled(vm.password == nil)
                }
                LabeledContent("SSH") {
                    Button(copied == "ssh" ? "Copied" : "Copy Command") { copy("vmac ssh --vm \(Self.shellQuote(vm.bundle.root.path))", tag: "ssh") }
                }
            }
            Section("Folder") {
                LabeledContent("Path") {
                    Button(Paths.tildify(vm.bundle.root.path)) { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) }
                        .buttonStyle(.link).help("Reveal in Finder")
                }
                LabeledContent("Snapshots", value: vm.snapshots.isEmpty ? "none" : vm.snapshots.joined(separator: ", "))
            }
        }
        .formStyle(.grouped)
        .onAppear { vm.refreshThumbnail(force: true) }
    }

    func copy(_ s: String, tag: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        copied = tag
        Task { try? await Task.sleep(for: .seconds(2)); if copied == tag { copied = nil } }
    }

    static func uptime(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        return s >= 3600 ? "\(s / 3600)h \((s % 3600) / 60)m" : "\(s / 60)m \(s % 60)s"
    }

    static func shellQuote(_ s: String) -> String {
        s.allSatisfy { $0.isLetter || $0.isNumber || "/._-~".contains($0) } ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: hardware

struct DisplayPreset: Identifiable, Hashable {
    var id: String
    var name: String
    var width: Int, height: Int, ppi: Int

    @MainActor static var all: [DisplayPreset] {
        var p = [
            DisplayPreset(id: "agent", name: "1440 × 900 at 1× (agent)", width: 1440, height: 900, ppi: 100),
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
        return DisplayPreset(id: "screen", name: "Match this screen (\(w) × \(h))", width: w, height: h, ppi: ppi)
    }
}

struct HardwareTab: View {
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
                CapNote(text: "Cap \(caps.softMaxCPU) (host cores − 1) · \(caps.host.performanceCores) performance cores · hard limit \(caps.hardMaxCPU)")
                if vm.draft.cpu > caps.softMaxCPU {
                    OverrideRow(on: $vm.draft.overrides.cpu, risk: "The host may stutter under load.")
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
                CapNote(text: "Cap \(caps.softMaxMemory) (host \(caps.host.memory) − \(Caps.hostMemoryReserve) reserve"
                        + (caps.memoryInUse.bytes > 0 ? " − \(caps.memoryInUse) for other running VMs" : "") + ") · hard limit \(caps.hardMaxMemory) · macOS needs 4G")
                if vm.draft.memory > caps.softMaxMemory {
                    OverrideRow(on: $vm.draft.overrides.memory, risk: "The host may swap heavily.")
                }
            }
            Section("Display") {
                LabeledContent {
                    Picker("", selection: Binding(get: { presetID }, set: { applyPreset($0) })) {
                        ForEach(DisplayPreset.all) { Text($0.name).tag($0.id) }
                        Text("Custom").tag("custom")
                    }
                    .labelsHidden()
                } label: { SettingLabel("Resolution", key: "display", vm: vm) }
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
                CapNote(text: "Up to \(caps.softMaxDisplay.width) × \(caps.softMaxDisplay.height) (largest screen). Below 120 ppi the guest renders at 1×; at 144 it uses HiDPI and shows half the points.")
                if vm.draft.display.width > caps.softMaxDisplay.width || vm.draft.display.height > caps.softMaxDisplay.height {
                    OverrideRow(on: $vm.draft.overrides.display, risk: "The guest may not offer that mode.")
                }
                Toggle(isOn: $vm.draft.display.autoResize) { SettingLabel("Resize to fit the window", key: "display.autoResize", vm: vm) }
                Picker(selection: $vm.draft.graphics) {
                    Text("Apple GPU (Metal)").tag(GraphicsMode.metal)
                    Text("None (SSH and agents only)").tag(GraphicsMode.none)
                } label: { SettingLabel("Graphics", key: "graphics", vm: vm) }
            }
            Section("Audio") {
                Toggle(isOn: $vm.draft.audio.output) { SettingLabel("Sound output", key: "audio.output", vm: vm) }
                Toggle(isOn: $vm.draft.audio.input) { SettingLabel("Microphone input", key: "audio.input", vm: vm) }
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

struct CapNote: View {
    let text: String
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary) }
}

/// Shown when a value is over a soft cap: the override toggle and what it risks.
struct OverrideRow: View {
    @Binding var on: Bool
    let risk: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: on ? "exclamationmark.triangle.fill" : "xmark.octagon.fill").foregroundStyle(on ? .orange : .red)
            Text(on ? "Above the cap (override on). \(risk)" : "Above the cap. \(risk)")
            Spacer()
            Toggle("Allow anyway", isOn: $on).toggleStyle(.checkbox)
        }
        .font(.callout)
    }
}

// MARK: storage

struct StorageTab: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library
    @State private var newSnapshot = ""
    @State private var confirmRestore: String?
    @State private var confirmDelete: String?
    @State private var confirmMove: String?
    @State private var confirmDiscard = false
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
                    if !vm.canEditDisks { Text(vm.state == .suspended ? "Shut the VM down to change its disks" : "Stop the VM to change its disks").font(.caption).foregroundStyle(.secondary) }
                }
                Picker(selection: $vm.draft.storage.sync) {
                    Text("Full (safest)").tag(DiskSyncMode.full)
                    Text("fsync (faster on external drives)").tag(DiskSyncMode.fsync)
                    Text("None (fastest, risky)").tag(DiskSyncMode.none)
                } label: { SettingLabel("Disk sync", key: "storage.sync", vm: vm) }
                Picker(selection: $vm.draft.storage.caching) {
                    Text("Automatic").tag(DiskCachingMode.auto)
                    Text("Cached by the host").tag(DiskCachingMode.cached)
                    Text("Uncached").tag(DiskCachingMode.uncached)
                } label: { SettingLabel("Caching", key: "storage.caching", vm: vm) }
            }
            Section {
                DriveRankList(refs: $vm.draft.storage.drives, custom: $vm.draft.storage.customDrives,
                              drives: library.drives, automatic: library.poolOrder)
            } header: {
                SettingLabel("Drive priority", key: "storage.drives", vm: vm)
            }
            Section("Snapshots") {
                if vm.snapshots.isEmpty { Text("No snapshots").foregroundStyle(.secondary) }
                ForEach(vm.snapshots, id: \.self) { s in
                    HStack {
                        Image(systemName: "camera.metering.center.weighted")
                        Text(s)
                        if s == "clean" { Text("as created").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button("Restore…") { confirmRestore = s }.disabled(!vm.canEditDisks)
                        Button { confirmDelete = s } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete snapshot").disabled(vm.isBusy)
                    }
                }
                HStack {
                    TextField("Snapshot name", text: $newSnapshot, prompt: Text("new snapshot name")).labelsHidden().frame(maxWidth: 220)
                    Button("Take Snapshot") { vm.takeSnapshot(newSnapshot); newSnapshot = "" }
                        .disabled(!vm.canEditDisks || newSnapshot.isEmpty || vm.snapshots.contains(newSnapshot))
                    Button("Clone…") { library.cloning = vm }.disabled(vm.isBusy)
                    Spacer()
                    if !vm.canEditDisks { Text("Snapshots need the VM stopped").font(.caption).foregroundStyle(.secondary) }
                }
            }
            if vm.state == .suspended {
                Section("Saved session") {
                    LabeledContent("Location", value: Paths.tildify(vm.bundle.stateURL.path))
                    LabeledContent("Size", value: DiskMover.allocated(vm.bundle.stateURL).description)
                    HStack {
                        Text("Resuming brings back open apps. Discard it to boot fresh next time.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Discard…", role: .destructive) { confirmDiscard = true }
                    }
                }
            }
            Section("Drives on this Mac") {
                ForEach(library.drives, id: \.volumeUUID) { DriveRow(drive: $0) }
                Text("Rank combines bus and measured speed (`vmac storage bench`). Usable = free − reserve.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Restore snapshot \(confirmRestore ?? "")?", isPresented: Binding(get: { confirmRestore != nil }, set: { if !$0 { confirmRestore = nil } })) {
            Button("Restore", role: .destructive) { if let s = confirmRestore { vm.restoreSnapshot(s) } }
        } message: {
            let newer = confirmRestore.map { Snapshots(vm.bundle).newerDisks(than: $0, cfg: vm.saved, drives: library.drives) } ?? []
            Text("The VM's disks go back to that snapshot. Everything since is lost." + (newer.isEmpty ? "" : " \(newer.joined(separator: ", ")) (added after it) will be emptied: the restored system can't unlock disks it never formatted."))
        }
        .sheet(isPresented: $addingDisk) { AddDiskSheet(vm: vm, drives: library.drives) }
        .sheet(item: $growing) { GrowDiskSheet(vm: vm, name: $0.name, disk: $0.disk, drive: $0.drive) }
        .confirmationDialog("Remove \(confirmRemoveDisk ?? "")?", isPresented: Binding(get: { confirmRemoveDisk != nil }, set: { if !$0 { confirmRemoveDisk = nil } })) {
            Button("Remove and Delete", role: .destructive) { if let d = confirmRemoveDisk { vm.removeDisk(d) } }
        } message: { Text("The disk image and its snapshots are deleted. Everything on it is lost.") }
        .confirmationDialog("Delete snapshot \(confirmDelete ?? "")?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Delete", role: .destructive) { if let s = confirmDelete { vm.deleteSnapshot(s) } }
        } message: { Text(confirmDelete == "clean" ? "Without 'clean', `vmac reset` has nothing to go back to." : "This can't be undone.") }
        .confirmationDialog("Move disks to \(confirmMove ?? "")?", isPresented: Binding(get: { confirmMove != nil }, set: { if !$0 { confirmMove = nil } })) {
            Button("Move") { if let d = confirmMove { vm.moveDisks(to: d) } }
        } message: { Text("The disks and their snapshots are copied, verified, then the old copies are removed. This can take a while.") }
        .confirmationDialog("Discard the saved session?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { vm.discardState() }
        } message: { Text("Open apps and unsaved work in the VM are lost; the next start boots fresh.") }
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

struct DriveRow: View {
    let drive: Drive

    var body: some View {
        let used = drive.total.bytes > 0 ? 1 - Double(drive.available.bytes) / Double(drive.total.bytes) : 0
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: drive.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                Text(drive.name).fontWeight(.medium)
                Text(drive.kindLabel).foregroundStyle(.secondary)
                Spacer()
                Text("rank \(drive.score)").monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: used).tint(drive.usable.bytes < (8 << 30) ? .orange : .accentColor)
            HStack {
                Text("\(drive.available.description) free of \(drive.total.description) · \(drive.usable.description) usable")
                Spacer()
                switch drive.eligibility() {
                case .vmDisks: EmptyView()
                case .cacheOnly(let why): Text("installer cache only: \(why)")
                case .excluded(let why): Text("not usable: \(why)")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

// MARK: region

struct RegionTab: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section {
                LabeledContent { SearchPicker(title: "Regions", items: RegionCatalog.locales, selection: vm.draft.region.locale) { vm.draft.region.locale = $0 } }
                    label: { SettingLabel("Region format", key: "region.locale", vm: vm) }
                LabeledContent {
                    SearchPicker(title: "Time zones", items: RegionCatalog.timeZones.map { .init(id: $0, name: $0 == "auto" ? "Same as this Mac" : $0) },
                                 selection: vm.draft.region.timezone) { vm.draft.region.timezone = $0 }
                } label: { SettingLabel("Time zone", key: "region.timezone", vm: vm) }
                LabeledContent {
                    OrderedChoices(title: "Languages", items: RegionCatalog.languages, values: $vm.draft.region.languages)
                } label: { SettingLabel("Preferred languages", key: "region.languages", vm: vm) }
                LabeledContent {
                    OrderedChoices(title: "Keyboard layouts", items: RegionCatalog.keyboardLayouts.map { .init(id: $0, name: $0) }, values: $vm.draft.region.keyboardLayouts)
                } label: { SettingLabel("Keyboard layouts", key: "region.keyboardLayouts", vm: vm) }
            }
            Section {
                Picker(selection: $vm.draft.region.units) {
                    Text("Metric").tag("metric"); Text("Imperial").tag("imperial")
                } label: { SettingLabel("Units", key: "region.units", vm: vm) }
                Picker(selection: $vm.draft.region.temperature) {
                    Text("Celsius").tag("C"); Text("Fahrenheit").tag("F")
                } label: { SettingLabel("Temperature", key: "region.temperature", vm: vm) }
                Toggle(isOn: $vm.draft.region.clock24h) { SettingLabel("24-hour clock", key: "region.clock24h", vm: vm) }
                Picker(selection: $vm.draft.region.firstWeekday) {
                    ForEach(["monday", "sunday", "saturday"], id: \.self) { Text($0.capitalized).tag($0) }
                } label: { SettingLabel("First day of week", key: "region.firstWeekday", vm: vm) }
                LabeledContent {
                    TextField("", text: Binding(get: { vm.draft.region.hostname ?? "" }, set: { vm.draft.region.hostname = $0.isEmpty ? nil : $0 }),
                              prompt: Text(vm.draft.name))
                } label: { SettingLabel("Host name", key: "region.hostname", vm: vm) }
            }
            GuestApplySection(vm: vm, what: "Region settings")
        }
        .formStyle(.grouped)
    }
}

/// Region and guest settings live inside the guest: they reach it through the setup script.
struct GuestApplySection: View {
    let vm: VMItem
    let what: String

    var body: some View {
        Section {
            HStack {
                Text("\(what) are applied inside the guest. Save, then apply them to the running VM.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Apply to VM") { vm.applyGuestSettings() }
                    .disabled(vm.state != .running || vm.isDirty || vm.isBusy)
                    .help(vm.isDirty ? "Save first" : vm.state != .running ? "Start the VM first" : "Runs `vmac config apply`")
            }
            if vm.draft.region.keyboardLayouts != ["U.S."] {
                Text("Keyboard layouts other than U.S. are saved but not applied yet (they need vmac-agent).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: guest

struct GuestTab: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section {
                Picker(selection: $vm.draft.guest.appearance) {
                    Text("Light").tag("light"); Text("Dark").tag("dark")
                } label: { SettingLabel("Appearance", key: "guest.appearance", vm: vm) }
                    .pickerStyle(.segmented)
            }
            Section {
                Toggle(isOn: $vm.draft.guest.automationDefaults) { SettingLabel("Automation-friendly defaults", key: "guest.automationDefaults", vm: vm) }
                Text("Autocorrect, smart quotes and animations off; no sleep, screen saver or \"What's New\" prompts. Makes the guest predictable for agents and scripts.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(isOn: $vm.draft.performance.leanGuest) { SettingLabel("Lean guest", key: "performance.leanGuest", vm: vm) }
                Text("Siri, suggestions, Game Center, analytics, Time Machine and update checks off.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Guest defaults") }
            Section("Clipboard") {
                Picker(selection: $vm.draft.clipboard) {
                    Text("Off").tag(ClipboardMode.off)
                    Text("Host → guest").tag(ClipboardMode.hostToGuest)
                    Text("Both ways").tag(ClipboardMode.both)
                } label: { SettingLabel("Sharing", key: "clipboard", vm: vm) }
                    .disabled(true)
                Text("Automatic clipboard sync comes in a later version; `vmac clipboard` copies on demand.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Account") {
                LabeledContent { Text(vm.saved.user.username) } label: { SettingLabel("User", key: "user.username", vm: vm) }
                LabeledContent { Text(vm.saved.user.fullName) } label: { SettingLabel("Full name", key: "user.fullName", vm: vm) }
                LabeledContent { Text(vm.saved.user.autoLogin ? "On" : "Off") } label: { SettingLabel("Log in automatically", key: "user.autoLogin", vm: vm) }
                LabeledContent { Text(vm.saved.user.sudoNoPassword ? "On" : "Off") } label: { SettingLabel("sudo without password", key: "user.sudoNoPassword", vm: vm) }
            }
            GuestApplySection(vm: vm, what: "Guest defaults")
        }
        .formStyle(.grouped)
    }
}

// MARK: performance

struct PerformanceTab: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library
    @State private var report: PerfReport?
    @State private var profileChanges: [String] = []

    var body: some View {
        Form {
            Section {
                Picker("Profile", selection: Binding(get: { vm.draft.matchingProfile ?? .custom },
                                                     set: { if $0 != .custom { profileChanges = vm.apply(profile: $0) } })) {
                    Text("Agent").tag(PerfProfile.agent)
                    Text("Balanced").tag(PerfProfile.balanced)
                    Text("Desktop").tag(PerfProfile.desktop)
                    if vm.draft.matchingProfile == nil { Text("Custom").tag(PerfProfile.custom) }
                }
                .pickerStyle(.segmented)
                Text((vm.draft.matchingProfile ?? .custom).summary).font(.caption).foregroundStyle(.secondary)
                if !profileChanges.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(profileChanges, id: \.self) { Text($0).font(.caption.monospaced()) }
                    }
                }
            } footer: {
                Text("A profile writes the values below (and display, audio, caching). Changing one by hand makes it Custom.")
            }
            Section("Settings") {
                Picker(selection: $vm.draft.performance.stopAction) {
                    Text("Shut down").tag(StopAction.shutdown)
                    Text("Suspend (resume with apps open)").tag(StopAction.suspend)
                } label: { SettingLabel("Stop", key: "performance.stopAction", vm: vm) }
                Picker(selection: $vm.draft.window.default) {
                    Text("Headless").tag(WindowMode.headless)
                    Text("Window").tag(WindowMode.window)
                    Text("Fullscreen").tag(WindowMode.fullscreen)
                } label: { SettingLabel("Opens as", key: "window.default", vm: vm) }
                Picker(selection: $vm.draft.performance.headlessFrames) {
                    Text("Always ready (fast screenshots)").tag(HeadlessFrames.always)
                    Text("Release when idle").tag(HeadlessFrames.auto)
                } label: { SettingLabel("Screen capture", key: "performance.headlessFrames", vm: vm) }
                Picker(selection: $vm.draft.performance.stateDrive) {
                    Text("Automatic (fastest with room)").tag("auto")
                    ForEach(library.drives.filter { $0.eligibility() == .vmDisks }, id: \.volumeUUID) { Text($0.name).tag($0.name) }
                    if vm.draft.performance.stateDrive != "auto" && !library.drives.contains(where: { $0.name == vm.draft.performance.stateDrive }) {
                        Text("\(vm.draft.performance.stateDrive) (not connected)").tag(vm.draft.performance.stateDrive)
                    }
                } label: { SettingLabel("Saved session on", key: "performance.stateDrive", vm: vm) }
                Toggle(isOn: $vm.draft.performance.warmSnapshot) { SettingLabel("Warm clean snapshot", key: "performance.warmSnapshot", vm: vm) }
                Text("Used when a VM is created: boot once more so `reset` starts without first-boot jobs.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Measured") {
                if let r = report {
                    LabeledContent("Last cold start", value: r.lastColdStart.map { String(format: "%.0f s to desktop", $0) } ?? "—")
                    LabeledContent("Last resume", value: r.lastResume.map { String(format: "%.0f s", $0) } ?? "—")
                    if let b = r.lastBench {
                        LabeledContent("Last benchmark", value: String(b.date.prefix(16)).replacingOccurrences(of: "T", with: " "))
                        ForEach(PerfBench.metricOrder.filter { b.metrics[$0.0] != nil }, id: \.0) { m in
                            LabeledContent(m.1.prefix(1).uppercased() + m.1.dropFirst(), value: Self.format(b.metrics[m.0]!, unit: m.2))
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
                HStack {
                    Text("A benchmark takes about 4 minutes and needs the VM stopped or idle.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Run Benchmark") { vm.bench() }.disabled(vm.isBusy || vm.isDirty)
                }
            }
            Section("This Mac") {
                let load = library.hostLoad
                LabeledContent("Memory pressure", value: load.pressure)
                LabeledContent("Swap used", value: load.swapUsed.description)
                if load.lowPowerMode { Label("Low Power Mode is on", systemImage: "bolt.slash").foregroundStyle(.orange) }
                ForEach(report?.suggestions ?? [], id: \.self) { s in
                    Label(s, systemImage: "lightbulb").font(.callout)
                }
            }
        }
        .formStyle(.grouped)
        .task(id: vm.saved) {
            let b = vm.bundle
            report = await Task.detached { try? PerfReport.make(b) }.value
        }
    }

    static func format(_ v: Double, unit: String) -> String {
        switch unit {
        case "s": return String(format: "%.1f s", v)
        case "ms": return String(format: "%.0f ms", v)
        case "%": return String(format: "%.0f %%", v)
        case "MB": return String(format: "%.0f MB", v)
        default: return String(format: "%.2f %@", v, unit)
        }
    }
}

// MARK: advanced

struct AdvancedTab: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section {
                ForEach(Self.overrides, id: \.key) { o in
                    Toggle(isOn: binding(o.key)) {
                        VStack(alignment: .leading, spacing: 2) {
                            SettingLabel(o.title, key: "overrides.\(o.key)", vm: vm)
                            Text(o.risk).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Cap overrides") } footer: {
                Text("Soft caps keep the host usable. Hard limits (host cores, host RAM, 2 running VMs) can't be lifted.")
            }
            Section("Network") {
                Picker(selection: $vm.draft.network.mode) {
                    Text("vmac router (internet, not this Mac or LAN)").tag(NetworkMode.vmac)
                    Text("NAT (shared with this Mac)").tag(NetworkMode.nat)
                    Text("None").tag(NetworkMode.none)
                } label: { SettingLabel("Mode", key: "network.mode", vm: vm) }
                LabeledContent { TextField("", text: $vm.draft.network.mac).font(.body.monospaced()) }
                    label: { SettingLabel("MAC address", key: "network.mac", vm: vm) }
                if vm.draft.network.mode == .none {
                    Text("Without network there's no SSH: exec, cp and region settings stop working.").font(.caption).foregroundStyle(.orange)
                }
                if vm.draft.network.mode == .nat {
                    Text("With NAT the guest can reach services on this Mac and devices on your LAN.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if vm.draft.network.mode == .vmac {
                Section {
                    Toggle("Internet", isOn: netKeyword("internet", allowedByDefault: true))
                    Toggle("This Mac (as host.vmac.internal)", isOn: netKeyword("host", allowedByDefault: false))
                    Toggle("Local network", isOn: netKeyword("lan", allowedByDefault: false))
                    LabeledContent("Also allow") {
                        TextField("", text: netList(\.allow), prompt: Text("github.com, 192.168.1.20"))
                    }
                    LabeledContent("Also block") {
                        TextField("", text: netList(\.block), prompt: Text("example.com, 1.2.3.0/24"))
                    }
                    LabeledContent("Port forwards") {
                        TextField("", text: netList(\.forward, keywords: false), prompt: Text("8080:80"))
                    }
                    Toggle(isOn: $vm.draft.network.log) { SettingLabel("Traffic log", key: "network.log", vm: vm) }
                } header: { SettingLabel("Network rules", key: "network.allow", vm: vm) } footer: {
                    Text("Names cover their subdomains. A forward like 8080:80 lets this Mac's 127.0.0.1:8080 reach the guest's port 80. Rules reach a running VM when you save; `vmac net log` shows the traffic.")
                }
            }
            Section {
                ForEach($vm.draft.shares.indices, id: \.self) { i in
                    HStack {
                        Image(systemName: "folder")
                        VStack(alignment: .leading) {
                            TextField("Name", text: $vm.draft.shares[i].name)
                            Text(Paths.tildify(vm.draft.shares[i].host)).font(.caption).foregroundStyle(.secondary)
                        }
                        Toggle("Read only", isOn: $vm.draft.shares[i].readOnly).toggleStyle(.checkbox)
                        Button { vm.draft.shares.remove(at: i) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help("Remove")
                    }
                }
                Button("Add Folder…") { addShare() }
            } header: { SettingLabel("Shared folders", key: "shares", vm: vm) } footer: {
                Text("Read-only unless you untick it. The guest sees them under /Volumes/My Shared Files.")
            }
            Section("Input devices") {
                Picker(selection: $vm.draft.keyboard) {
                    Text("Mac keyboard").tag(KeyboardKind.mac); Text("USB keyboard").tag(KeyboardKind.usb)
                } label: { SettingLabel("Keyboard", key: "keyboard", vm: vm) }
                Toggle(isOn: Binding(get: { vm.draft.pointer.contains(.trackpad) }, set: { setPointer(.trackpad, $0) })) {
                    SettingLabel("Trackpad (gestures)", key: "pointer", vm: vm)
                }
                Toggle(isOn: Binding(get: { vm.draft.pointer.contains(.absolute) }, set: { setPointer(.absolute, $0) })) {
                    Text("Absolute pointer (needed for agents)")
                }
            }
            Section("Window") {
                Picker(selection: $vm.draft.window.inputMode) {
                    Text("Shared").tag(InputMode.shared)
                    Text("View only (agent has control)").tag(InputMode.api)
                    Text("Agents locked out").tag(InputMode.user)
                } label: { SettingLabel("Input", key: "window.inputMode", vm: vm) }
                Toggle(isOn: $vm.draft.window.captureSystemKeys) { SettingLabel("Send system shortcuts to the guest", key: "window.captureSystemKeys", vm: vm) }
                LabeledContent {
                    TextField("", text: $vm.draft.window.screen, prompt: Text("main"))
                } label: { SettingLabel("Screen", key: "window.screen", vm: vm) }
                Text("main, external, a number or part of a monitor's name (`vmac view --list-screens`).").font(.caption).foregroundStyle(.secondary)
            }
            Section("File") {
                HStack {
                    Button("Open vmac.json") { NSWorkspace.shared.open(vm.bundle.configURL) }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) }
                }
            }
        }
        .formStyle(.grouped)
    }

    struct OverrideInfo { var key: String; var title: String; var risk: String }
    static let overrides = [
        OverrideInfo(key: "cpu", title: "CPU above host cores − 1", risk: "The host may stutter under load."),
        OverrideInfo(key: "memory", title: "Memory above host RAM − 2G", risk: "The host may swap heavily."),
        OverrideInfo(key: "display", title: "Display larger than any screen", risk: "The guest may not offer that mode."),
        OverrideInfo(key: "disk", title: "Disks larger than free space", risk: "The guest can fill the drive; vmac pauses it when space runs low."),
        OverrideInfo(key: "nonApfsDisks", title: "Disks on non-APFS drives", risk: "No sparse files or snapshots: images take their full size."),
    ]

    func binding(_ key: String) -> Binding<Bool> {
        let kp: WritableKeyPath<Overrides, Bool> = switch key {
        case "cpu": \.cpu
        case "memory": \.memory
        case "display": \.display
        case "disk": \.disk
        default: \.nonApfsDisks
        }
        return Binding(get: { vm.draft.overrides[keyPath: kp] }, set: { vm.draft.overrides[keyPath: kp] = $0 })
    }

    func setPointer(_ k: PointerKind, _ on: Bool) {
        if on { if !vm.draft.pointer.contains(k) { vm.draft.pointer.append(k) } }
        else if vm.draft.pointer.count > 1 { vm.draft.pointer.removeAll { $0 == k } }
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

    func addShare() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.prompt = "Share"
        guard p.runModal() == .OK, let u = p.url else { return }
        var name = u.lastPathComponent
        var n = 2
        while vm.draft.shares.contains(where: { $0.name == name }) { name = "\(u.lastPathComponent) \(n)"; n += 1 }
        vm.draft.shares.append(ShareSpec(host: u.path, name: name, readOnly: true))
    }
}

// MARK: app settings (⌘,): the storage pool

struct StoragePoolSettings: View {
    @State private var pool = StoragePool.load()
    @State private var drives = DriveScanner.scan(bench: StoragePool.load().bench).sorted { $0.score > $1.score }
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                ForEach(drives, id: \.volumeUUID) { d in
                    HStack {
                        Toggle(isOn: Binding(get: { pool.contains(d) && !pool.isAuto }, set: { set(d, $0) })) {
                            VStack(alignment: .leading) {
                                Text(d.name)
                                Text("\(d.kindLabel) · \(d.usable.description) usable · rank \(d.score)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(d.eligibility() != .vmDisks)
                        Spacer()
                        if pool.defaultVolumeUUID == d.volumeUUID { Text("default").font(.caption).foregroundStyle(.secondary) }
                        else if d.eligibility() == .vmDisks {
                            Button("Make Default") { pool.defaultVolumeUUID = d.volumeUUID; save() }.buttonStyle(.link)
                        }
                    }
                }
            } header: { Text("Drives for new VMs") } footer: {
                Text(pool.isAuto ? "None ticked: every eligible drive is used, fastest first." : "Only ticked drives get new VM disks. Existing VMs keep theirs.")
            }
            if let e = error { Text(e).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .navigationTitle("Storage Pool")
    }

    func set(_ d: Drive, _ on: Bool) {
        if on {
            if !pool.members.contains(where: { $0.volumeUUID == d.volumeUUID }) {
                pool.members.append(.init(volumeUUID: d.volumeUUID, name: d.name, addedAt: Date()))
            }
        } else {
            pool.members.removeAll { $0.volumeUUID == d.volumeUUID }
            if pool.defaultVolumeUUID == d.volumeUUID { pool.defaultVolumeUUID = nil }
        }
        save()
    }

    func save() {
        do { try pool.save(); error = nil } catch { self.error = error.localizedDescription }
    }
}
