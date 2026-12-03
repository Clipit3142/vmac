import AppKit
import SwiftUI
import VMacCore

// MARK: overview

/// The VM at a glance: live view and state, a row per area that opens where it's set, and how to reach the guest.
struct OverviewTab: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library
    @State private var copied: String?

    var body: some View {
        let c = vm.saved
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
                        if let v = macOSVersion { Label(v, systemImage: "apple.logo").foregroundStyle(.secondary) }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) } label: {
                            Label(Paths.tildify(vm.bundle.root.path), systemImage: "folder")
                        }
                        .buttonStyle(.link).help("Reveal in Finder")
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            Section("At a glance") {
                GlanceRow(symbol: "cpu", tint: .blue, title: "CPU & memory", value: "\(c.cpu) cores · \(c.memory)") { open(.hardware, .compute) }
                GlanceRow(symbol: "display", tint: .indigo, title: "Display",
                          value: "\(c.display.width) × \(c.display.height)",
                          detail: "\(c.display.ppi) ppi" + (c.graphics == .none ? " · no graphics" : "")) { open(.hardware, .display) }
                GlanceRow(symbol: "internaldrive", tint: .gray, title: "Storage", value: storage.value, detail: storage.detail,
                          warning: c.storage.hasNoDrives) { open(.hardware, .storage) }
                GlanceRow(symbol: "network", tint: .teal, title: "Network", value: network, detail: vm.live?.ip) { open(.hardware, .network) }
                GlanceRow(symbol: "clock.arrow.circlepath", tint: .green, title: "Snapshots",
                          value: vm.snapshots.isEmpty ? "None" : "\(vm.snapshots.count)",
                          detail: vm.snapshots.isEmpty ? nil : vm.snapshots.prefix(3).joined(separator: ", ") + (vm.snapshots.count > 3 ? "…" : "")) { open(.snapshots) }
                GlanceRow(symbol: "gauge.with.dots.needle.67percent", tint: .orange, title: "Performance",
                          value: (c.matchingProfile ?? .custom).rawValue.capitalized,
                          detail: c.performance.stopAction == .suspend ? "suspends when stopped" : "shuts down when stopped") { open(.performance) }
            }
            Section("Access") {
                LabeledContent("IP address", value: vm.live?.ip ?? "—")
                LabeledContent("User", value: c.user.username)
                LabeledContent("Password") {
                    Button(copied == "pw" ? "Copied" : "Copy Password") { copy(vm.password ?? "", tag: "pw") }
                        .disabled(vm.password == nil)
                }
                LabeledContent("SSH") {
                    Button(copied == "ssh" ? "Copied" : "Copy Command") { copy("vmac ssh --vm \(Self.shellQuote(vm.bundle.root.path))", tag: "ssh") }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { vm.refreshThumbnail(force: true) }
    }

    var macOSVersion: String? {
        let v = [vm.saved.macos.version, vm.saved.macos.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        return v.isEmpty ? nil : "macOS \(v)"
    }

    var storage: (value: String, detail: String?) {
        let disks = [vm.saved.storage.boot] + vm.saved.storage.data
        let urls = disks.compactMap { try? vm.bundle.resolve($0, drives: library.drives) }
        let used = urls.reduce(ByteSize.gib(0)) { $0 + DiskMover.allocated($1) }
        let value = urls.count == disks.count ? "\(used) used of \(vm.saved.storage.totalSize)" : "\(vm.saved.storage.totalSize)"
        if vm.saved.storage.hasNoDrives { return (value, "no drives selected: it won't start") }
        let home = urls.first.flatMap { DriveScanner.drive(containing: $0, in: library.drives) }?.name
        let parts = [home.map { "on \($0)" }, disks.count > 1 ? "\(disks.count - 1) data disk\(disks.count == 2 ? "" : "s")" : nil,
                     urls.count < disks.count ? "a drive isn't connected" : nil].compactMap { $0 }
        return (value, parts.isEmpty ? nil : parts.joined(separator: " · "))
    }

    var network: String {
        switch vm.saved.network.mode {
        case .vmac: "vmac router"
        case .nat: "NAT"
        case .none: "None"
        case .bridged: "Bridged"
        }
    }

    func open(_ tab: SettingsTab, _ pane: HardwarePane? = nil) {
        if let p = pane { library.hardwarePane = p }
        library.tab = tab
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

/// One area of the VM: an icon tile, a summary, and a chevron; the whole row opens where it's set.
struct GlanceRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let value: String
    var detail: String?
    var warning = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.gradient))
                Text(title)
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text(value).monospacedDigit()
                    if let d = detail {
                        Text(d).font(.caption).foregroundStyle(warning ? Color.orange : Color.secondary).lineLimit(1)
                    }
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the \(title.lowercased()) settings")
    }
}

// MARK: general

/// What the VM is called and how it fits in with this Mac: window behaviour and what it shares.
struct GeneralTab: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    TextField("", text: $vm.draft.name, prompt: Text("Name"))
                } label: { SettingLabel("Name", key: "name", vm: vm) }
                LabeledContent("Folder") {
                    Button(Paths.tildify(vm.bundle.root.path)) { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) }
                        .buttonStyle(.link).help("Reveal in Finder")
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
                CapNote(text: "main, external, a number or part of a monitor's name (vmac view --list-screens lists them).")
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
            Section {
                Picker(selection: $vm.draft.clipboard) {
                    Text("Off").tag(ClipboardMode.off)
                    Text("Host → guest").tag(ClipboardMode.hostToGuest)
                    Text("Both ways").tag(ClipboardMode.both)
                } label: { SettingLabel("Clipboard", key: "clipboard", vm: vm) }
                    .disabled(true)
            } footer: {
                Text("Automatic clipboard sync comes in a later version; `vmac clipboard` copies on demand.")
            }
        }
        .formStyle(.grouped)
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

// MARK: macOS

/// Settings made inside the guest's macOS (not its virtual hardware). They reach it through the setup script.
struct MacOSTab: View {
    @Bindable var vm: VMItem

    var body: some View {
        Form {
            Section {
                HStack(alignment: .firstTextBaseline) {
                    Label("These are set inside the VM's macOS. Save, then apply them to the running VM.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply to VM") { vm.applyGuestSettings() }
                        .disabled(vm.state != .running || vm.isDirty || vm.isBusy)
                        .help(vm.isDirty ? "Save first" : vm.state != .running ? "Start the VM first" : "Runs `vmac config apply`")
                }
            }
            Section("Language & Region") {
                LabeledContent { SearchPicker(title: "Regions", items: RegionCatalog.locales, selection: vm.draft.region.locale) { vm.draft.region.locale = $0 } }
                    label: { SettingLabel("Region", key: "region.locale", vm: vm) }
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
                if vm.draft.region.keyboardLayouts != ["U.S."] {
                    CapNote(text: "Keyboard layouts other than U.S. are saved but not applied yet (they need vmac-agent).")
                }
            }
            Section("Formats") {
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
            }
            Section("Appearance") {
                Picker(selection: $vm.draft.guest.appearance) {
                    Text("Light").tag("light"); Text("Dark").tag("dark")
                } label: { SettingLabel("Appearance", key: "guest.appearance", vm: vm) }
                    .pickerStyle(.segmented)
            }
            Section("Behavior") {
                Toggle(isOn: $vm.draft.guest.automationDefaults) {
                    SettingLabel("Automation-friendly defaults", key: "guest.automationDefaults", vm: vm)
                    Text("Autocorrect, smart quotes and animations off; no sleep, screen saver or \"What's New\" prompts. Makes the guest predictable for agents and scripts.")
                }
                Toggle(isOn: $vm.draft.performance.leanGuest) {
                    SettingLabel("Lean guest", key: "performance.leanGuest", vm: vm)
                    Text("Siri, suggestions, Game Center, analytics, Time Machine and update checks off.")
                }
            }
            Section("Account") {
                LabeledContent {
                    TextField("", text: Binding(get: { vm.draft.region.hostname ?? "" }, set: { vm.draft.region.hostname = $0.isEmpty ? nil : $0 }),
                              prompt: Text(vm.draft.name))
                } label: { SettingLabel("Computer name", key: "region.hostname", vm: vm) }
                LabeledContent { Text(vm.saved.user.username) } label: { SettingLabel("User", key: "user.username", vm: vm) }
                LabeledContent { Text(vm.saved.user.fullName) } label: { SettingLabel("Full name", key: "user.fullName", vm: vm) }
                LabeledContent { Text(vm.saved.user.autoLogin ? "On" : "Off") } label: { SettingLabel("Log in automatically", key: "user.autoLogin", vm: vm) }
                LabeledContent { Text(vm.saved.user.sudoNoPassword ? "On" : "Off") } label: { SettingLabel("sudo without password", key: "user.sudoNoPassword", vm: vm) }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: snapshots

/// Saved copies of the whole system (its disks): take one, go back to one, or make a new VM from one.
struct SnapshotsTab: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library
    @State private var newName = ""
    @State private var confirmRestore: String?
    @State private var confirmDelete: String?
    @State private var confirmDiscard = false

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Name", text: $newName, prompt: Text(defaultName))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 240)
                        .onSubmit(save)
                        .help("Name for the snapshot; leave it empty to use the date and time")
                    Spacer()
                    Button("Save Snapshot", action: save)
                        .buttonStyle(.borderedProminent)
                        .disabled(!vm.canEditDisks || !nameOK)
                }
                Text(vm.canEditDisks ? "Saves the disks as they are now. Instant, and it takes almost no space until the VM changes."
                                     : vm.state == .suspended ? "Shut the VM down to save a snapshot (a suspended session isn't part of it)."
                                                              : "Stop the VM to save a snapshot.")
                    .font(.caption).foregroundStyle(nameOK || newName.isEmpty ? Color.secondary : Color.red)
                if !newName.isEmpty && !nameOK {
                    Text(vm.snapshots.contains(newName) ? "There's already a snapshot with that name." : "Use letters, digits, - _ and . (up to 64).")
                        .font(.caption).foregroundStyle(.red)
                }
            } header: { Text("Save the current system") }
            Section {
                if vm.snapshots.isEmpty {
                    Text("No snapshots yet").foregroundStyle(.secondary)
                }
                ForEach(sorted, id: \.self) { s in
                    HStack(spacing: 10) {
                        Image(systemName: s == "clean" ? "sparkles" : "clock.arrow.circlepath")
                            .foregroundStyle(.secondary).frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s)
                            Text(caption(s)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Restore…") { confirmRestore = s }.disabled(!vm.canEditDisks)
                            .help(vm.canEditDisks ? "Put the VM's disks back to this snapshot" : "Stop the VM to restore a snapshot")
                        Button { confirmDelete = s } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete snapshot").disabled(vm.isBusy)
                    }
                }
            } header: { Text("Saved snapshots") } footer: {
                Text("Restoring puts the disks back as they were; everything since is lost. 'clean' is the system as it was created; `vmac reset` goes back to it.")
            }
            if vm.state == .suspended {
                Section {
                    LabeledContent("Location", value: Paths.tildify(vm.bundle.stateURL.path))
                    LabeledContent("Size", value: DiskMover.allocated(vm.bundle.stateURL).description)
                    HStack {
                        Text("Resuming brings back open apps. Discard it to boot fresh next time.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Discard…", role: .destructive) { confirmDiscard = true }
                    }
                } header: { Text("Suspended session") }
            }
            Section {
                HStack {
                    Text("Make a separate VM from this one, or from one of its snapshots.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Clone…") { library.cloning = vm }.disabled(vm.isBusy)
                }
            } header: { Text("Copies") }
        }
        .formStyle(.grouped)
        .confirmationDialog("Restore snapshot \(confirmRestore ?? "")?", isPresented: Binding(get: { confirmRestore != nil }, set: { if !$0 { confirmRestore = nil } })) {
            Button("Restore", role: .destructive) { if let s = confirmRestore { vm.restoreSnapshot(s) } }
        } message: {
            let newer = confirmRestore.map { Snapshots(vm.bundle).newerDisks(than: $0, cfg: vm.saved, drives: library.drives) } ?? []
            Text("The VM's disks go back to that snapshot. Everything since is lost." + (newer.isEmpty ? "" : " \(newer.joined(separator: ", ")) (added after it) will be emptied: the restored system can't unlock disks it never formatted."))
        }
        .confirmationDialog("Delete snapshot \(confirmDelete ?? "")?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Delete", role: .destructive) { if let s = confirmDelete { vm.deleteSnapshot(s) } }
        } message: { Text(confirmDelete == "clean" ? "Without 'clean', `vmac reset` has nothing to go back to." : "This can't be undone.") }
        .confirmationDialog("Discard the suspended session?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) { vm.discardState() }
        } message: { Text("Open apps and unsaved work in the VM are lost; the next start boots fresh.") }
    }

    /// Newest first, with 'clean' (the original) last.
    var sorted: [String] {
        vm.snapshots.sorted { a, b in
            if (a == "clean") != (b == "clean") { return b == "clean" }
            return (taken(a) ?? .distantPast) > (taken(b) ?? .distantPast)
        }
    }

    func taken(_ s: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: vm.bundle.snapshotsDir.appendingPathComponent(s).path))?[.creationDate] as? Date
    }

    func caption(_ s: String) -> String {
        let when = taken(s).map { $0.formatted(date: .abbreviated, time: .shortened) }
        if s == "clean" { return ["as created", when].compactMap { $0 }.joined(separator: " · ") }
        return when.map { "saved \($0)" } ?? ""
    }

    var defaultName: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmm"
        return f.string(from: Date())
    }

    var nameToUse: String { newName.isEmpty ? defaultName : newName }

    var nameOK: Bool {
        let n = nameToUse
        return n.count <= 64 && !n.hasPrefix(".") && n.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } && !vm.snapshots.contains(n)
    }

    func save() {
        guard vm.canEditDisks, nameOK else { return }
        vm.takeSnapshot(nameToUse)
        newName = ""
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
                        SettingLabel(o.title, key: "overrides.\(o.key)", vm: vm)
                        Text(o.risk)
                    }
                }
            } header: { Text("Cap overrides") } footer: {
                Text("Soft caps keep the host usable. Hard limits (host cores, host RAM, 2 running VMs) can't be lifted.")
            }
            Section {
                HStack {
                    Button("Open vmac.json") { NSWorkspace.shared.open(vm.bundle.configURL) }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) }
                    Button("Open Host Log") { NSWorkspace.shared.open(vm.bundle.hostLogURL) }
                }
            } header: { Text("Files") } footer: {
                Text("Every setting here lives in vmac.json in the VM's folder; `vmac config set` changes it from the terminal.")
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
}
