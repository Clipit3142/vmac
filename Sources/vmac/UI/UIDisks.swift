import AppKit
import SwiftUI
import VMacCore

/// Add Data Disk: same rules as `vmac disk add` (the CLI checks them again).
struct AddDiskSheet: View {
    let vm: VMItem
    let drives: [Drive]
    @Environment(\.dismiss) private var dismiss
    @State private var sizeGiB = 50.0
    @State private var drive = "auto"
    @State private var label = ""

    var eligible: [Drive] { drives.filter { $0.eligibility() == .vmDisks } }
    var target: Drive? { drive == "auto" ? eligible.max { $0.usable < $1.usable } : eligible.first { $0.name == drive } }
    var maxGiB: Double { max(2, (target?.usable.gibValue ?? 64).rounded(.down)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add Data Disk").font(.title2.bold()).padding([.horizontal, .top], 20)
            Form {
                LabeledContent("Size") {
                    HStack {
                        Slider(value: $sizeGiB, in: 1...maxGiB, step: 1)
                        Text("\(Int(sizeGiB))G").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
                Picker("Drive", selection: $drive) {
                    Text("Fastest with room").tag("auto")
                    ForEach(eligible, id: \.volumeUUID) { Text("\($0.name) — \($0.usable.description) usable").tag($0.name) }
                }
                TextField("Name in the guest", text: $label, prompt: Text(defaultLabel))
                Text("Sparse: it only takes space as the guest writes. The guest formats it at its next start and links it as ~/\(linkName).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add Disk") {
                    vm.addDisk(size: .gib(UInt64(sizeGiB)), drive: drive == "auto" ? nil : drive, label: label.isEmpty ? nil : label)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(label.contains("/") || label.contains(":") || vm.saved.storage.guestLabels.contains(label))
            }
            .padding(20)
        }
        .frame(width: 520)
        .onChange(of: drive) { sizeGiB = min(sizeGiB, maxGiB) }
    }

    var n: Int { vm.saved.storage.data.count + 1 }
    var defaultLabel: String { n == 1 ? "VMac Data" : "VMac Data \(n)" }
    var linkName: String { n == 1 ? "Storage" : "Storage \(n)" }
}

/// Grow a disk: only bigger; the CLI moves macOS's recovery partition and checks space.
struct GrowDiskSheet: View {
    let vm: VMItem
    let name: String
    let disk: DiskSpec
    let drive: Drive?
    @Environment(\.dismiss) private var dismiss
    @State private var sizeGiB = 0.0

    var current: Double { disk.size.gibValue.rounded(.up) }
    var maxGiB: Double { max(current + 1, current + (drive?.usable.gibValue ?? 64).rounded(.down)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Grow \(name == "boot" ? "Boot Disk" : name)").font(.title2.bold()).padding([.horizontal, .top], 20)
            Form {
                LabeledContent("New size") {
                    HStack {
                        Slider(value: $sizeGiB, in: (current + 1)...maxGiB, step: 1)
                        Text("\(Int(sizeGiB))G").monospacedDigit().frame(width: 60, alignment: .trailing)
                    }
                }
                LabeledContent("Now", value: disk.size.description)
                Text(name == "boot"
                     ? "macOS keeps its recovery partition at the end of the disk; vmac moves it to the new end first, verifies it, and keeps a backup until it's done. The guest grows its volume at the next start. Disks can't shrink."
                     : "The guest grows the volume at its next start. Disks can't shrink.")
                    .font(.caption).foregroundStyle(.secondary)
                if !vm.snapshots.isEmpty {
                    Text("Snapshots keep the old size; restoring one shrinks the disk back.").font(.caption).foregroundStyle(.orange)
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Grow") { vm.growDisk(name, to: .gib(UInt64(sizeGiB))); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(20)
        }
        .frame(width: 520)
        .onAppear { sizeGiB = min(maxGiB, current + 16) }
    }
}

/// Clone a VM (`vmac clone`): from its current disks when it's off, or from a snapshot at any time.
struct CloneSheet: View {
    let vm: VMItem
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var parent = ""
    @State private var source = "current"

    var canUseCurrent: Bool { vm.state == .stopped }
    var problem: String? {
        if name.isEmpty { return "Enter a name" }
        if (try? Creator.validateName(name)) == nil { return "Start with a letter; use letters, digits, - or _" }
        if FileManager.default.fileExists(atPath: URL(fileURLWithPath: parent).appendingPathComponent(name).path) { return "\(name) already exists there" }
        if source == "current" && !canUseCurrent { return "\(vm.saved.name) is \(vm.state.label.lowercased()); clone a snapshot, or stop it first" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Clone \(vm.saved.name)").font(.title2.bold()).padding([.horizontal, .top], 20)
            Form {
                TextField("Name", text: $name, prompt: Text("\(vm.saved.name)-2"))
                LabeledContent("Location") {
                    HStack {
                        Text(Paths.tildify(parent)).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { choose() }
                    }
                }
                Picker("Copy", selection: $source) {
                    Text("Its disks as they are now").tag("current")
                    ForEach(vm.snapshots, id: \.self) { Text("Snapshot \($0)").tag($0) }
                }
                if let p = problem, !name.isEmpty { Text(p).font(.caption).foregroundStyle(.red) }
                Text("Disks on the same drive become APFS clones: instant, sharing space until either VM writes. The clone gets its own machine ID, network address and host name, the same account and password, and its own clean snapshot.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Clone") {
                    vm.clone(name: name, parent: parent, snapshot: source == "current" ? nil : source)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(problem != nil)
            }
            .padding(20)
        }
        .frame(width: 540)
        .onAppear {
            parent = vm.bundle.root.deletingLastPathComponent().path
            if !canUseCurrent { source = vm.snapshots.contains("clean") ? "clean" : (vm.snapshots.first ?? "current") }
        }
    }

    func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = URL(fileURLWithPath: parent)
        p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { parent = u.path }
    }
}
