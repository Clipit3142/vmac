import AppKit
import SwiftUI
import VMacCore

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: shared rows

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
