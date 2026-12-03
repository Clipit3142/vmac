import AppKit
import SwiftUI
import VMacCore

/// A step-by-step `vmac create`: the review step runs `vmac create --dry-run` with the same arguments, so the
/// placement and caps it shows are exactly what the real run will use.
struct NewVMSheet: View {
    @Environment(VMLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    enum Step: Int, CaseIterable { case basics, hardware, region, review
        var title: String { ["Name and Profile", "Hardware", "Region and Account", "Review"][rawValue] }
    }

    @State private var step = Step.basics
    @State private var o = CreateOptions()
    @State private var cpu = 4
    @State private var memoryGiB = 4.0
    @State private var diskGiB = 64.0
    @State private var displayID = "profile"
    @State private var useRegion = false
    @State private var password = ""
    @State private var preview: CLI.Result?
    @State private var previewing = false
    @State private var startError: String?
    @State private var driveRefs: [DriveRef] = []
    @State private var customDrives = false
    var noDrives: Bool { customDrives && driveRefs.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("New VM").font(.title2.bold())
                Spacer()
                Text("Step \(step.rawValue + 1) of \(Step.allCases.count): \(step.title)").foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20).padding(.bottom, 8)
            Form { content }
                .formStyle(.grouped)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if step != .basics { Button("Back") { step = Step(rawValue: step.rawValue - 1)! } }
                if step == .review {
                    Button("Create") { create() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(previewing || preview?.ok != true)
                } else {
                    Button("Next") { next() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(nameProblem != nil || (step == .hardware && noDrives))
                }
            }
            .padding(20)
        }
        .frame(width: 640, height: 600)
        .onAppear(perform: setDefaults)
    }

    @ViewBuilder var content: some View {
        switch step {
        case .basics: basics
        case .hardware: hardware
        case .region: region
        case .review: review
        }
    }

    // MARK: steps

    var basics: some View {
        Group {
            Section {
                TextField("Name", text: $o.name, prompt: Text("dev"))
                if let p = nameProblem, !o.name.isEmpty { Text(p).font(.caption).foregroundStyle(.red) }
                LabeledContent("Location") {
                    HStack {
                        Text(Paths.tildify(o.parent)).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { chooseFolder() }
                    }
                }
                Text("The VM is a folder named after it, holding its settings and password. Hardware lets you choose and rank the drives its disks go on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Profile", selection: $o.profile) {
                    Text("Agent").tag(PerfProfile.agent)
                    Text("Balanced").tag(PerfProfile.balanced)
                    Text("Desktop").tag(PerfProfile.desktop)
                }
                .pickerStyle(.segmented)
                Text(o.profile.summary).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var hardware: some View {
        let caps = Caps(host: library.host, memoryInUse: RunningVMs.memoryInUse())
        return Group {
            Section("Processor and memory") {
                LabeledContent("CPU") {
                    HStack {
                        Slider(value: Binding(get: { Double(cpu) }, set: { cpu = Int($0.rounded()) }), in: 2...Double(max(3, caps.hardMaxCPU)), step: 1)
                        Text("\(cpu) cores").monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                }
                LabeledContent("Memory") {
                    HStack {
                        Slider(value: $memoryGiB, in: 4...max(5, caps.hardMaxMemory.gibValue.rounded(.down)), step: 1)
                        Text("\(Int(memoryGiB))G").monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                }
                CapNote(text: "Caps: \(caps.softMaxCPU) CPU, \(caps.softMaxMemory) memory. Going above needs an override (Review shows the risk).")
            }
            Section("Disk") {
                LabeledContent("Size") {
                    HStack {
                        Slider(value: $diskGiB, in: 40...512, step: 8)
                        Text("\(Int(diskGiB))G").monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                }
                CapNote(text: "Sparse: it only uses space as the guest writes (a fresh macOS takes about 30G). If it doesn't fit the first drive below, the rest becomes a data disk on the next one.")
            }
            Section("Drives") {
                DriveRankList(refs: $driveRefs, custom: $customDrives, drives: library.drives, automatic: library.poolOrder,
                              emptyWarning: "No drives selected. Add one below, or turn off Choose and rank drives, to create the VM.")
            }
            Section("Display") {
                Picker("Resolution", selection: $displayID) {
                    Text("Profile default").tag("profile")
                    ForEach(DisplayPreset.all) { Text($0.name).tag($0.id) }
                }
                Toggle("Sound output", isOn: Binding(get: { o.audio ?? (o.profile != .agent) }, set: { o.audio = $0 }))
            }
        }
    }

    var region: some View {
        Group {
            Section {
                Toggle("Use this Mac's region", isOn: Binding(get: { !useRegion }, set: { useRegion = !$0 }))
                if useRegion {
                    LabeledContent("Region format") {
                        SearchPicker(title: "Regions", items: RegionCatalog.locales, selection: o.locale ?? Locale.current.identifier) { o.locale = $0 }
                    }
                    LabeledContent("Time zone") {
                        SearchPicker(title: "Time zones", items: RegionCatalog.timeZones.map { .init(id: $0, name: $0 == "auto" ? "Same as this Mac" : $0) },
                                     selection: o.timezone ?? "auto") { o.timezone = $0 }
                    }
                    LabeledContent("Languages") {
                        OrderedChoices(title: "Languages", items: RegionCatalog.languages,
                                       values: Binding(get: { o.languages ?? ["en-US"] }, set: { o.languages = $0 }))
                    }
                    Picker("Units", selection: Binding(get: { o.units ?? "metric" }, set: { o.units = $0 })) {
                        Text("Metric").tag("metric"); Text("Imperial").tag("imperial")
                    }
                }
            } header: { Text("Region") }
            Section("Account") {
                LabeledContent("User", value: "admin")
                TextField("Full name", text: Binding(get: { o.fullName ?? "" }, set: { o.fullName = $0.isEmpty ? nil : $0 }), prompt: Text("Admin"))
                SecureField("Password", text: $password, prompt: Text("random, saved in credentials.json"))
                Toggle("sudo without a password", isOn: $o.sudoNoPassword)
                if o.sudoNoPassword { Text("Anything running as admin in the guest can become root.").font(.caption).foregroundStyle(.orange) }
            }
            Section("Guest") {
                Picker("Appearance", selection: Binding(get: { o.appearance ?? "light" }, set: { o.appearance = $0 })) {
                    Text("Light").tag("light"); Text("Dark").tag("dark")
                }
                Toggle("Automation-friendly defaults", isOn: $o.automationDefaults)
                Toggle("Warm clean snapshot (+5–15 min, faster resets)", isOn: $o.warmSnapshot)
                Toggle("Keep the macOS installer for the next VM", isOn: $o.keepIPSW)
            }
        }
    }

    var review: some View {
        Group {
            Section("Command") {
                Text("vmac " + o.arguments().map(OverviewTab.shellQuote).joined(separator: " "))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            Section("What it will do") {
                if previewing {
                    HStack { ProgressView().controlSize(.small); Text("Checking caps, installer and drives…") }
                } else if let p = preview {
                    if !p.ok { Label("vmac create would fail:", systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
                    Text(p.output.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !p.ok, let r = Self.overrideNeeded(p.output) {
                        Toggle("Allow \(r) above its cap", isOn: Binding(get: { o.overrides.contains(r) }, set: { on in
                            if on { o.overrides.append(r) } else { o.overrides.removeAll { $0 == r } }
                            runPreview()
                        }))
                    }
                }
                if let e = startError { Text(e).foregroundStyle(.red) }
            }
            Section {
                Text("Creating takes 20–40 minutes (installer download, macOS install, first boot\(o.warmSnapshot ? ", warm-up" : "")). It keeps going if you close this window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: step) { runPreview() }
    }

    // MARK: logic

    var nameProblem: String? {
        if o.name.isEmpty { return "Enter a name" }
        if !o.name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }) || o.name.hasPrefix(".") {
            return "Use letters, digits, - _ ."
        }
        if FileManager.default.fileExists(atPath: URL(fileURLWithPath: o.parent).appendingPathComponent(o.name).path) {
            return "\(o.name) already exists in \(Paths.tildify(o.parent))"
        }
        return nil
    }

    func setDefaults() {
        guard o.parent.isEmpty else { return }
        o.parent = library.root.path
        let caps = Caps(host: library.host, memoryInUse: RunningVMs.memoryInUse())
        cpu = caps.defaultCPU
        memoryGiB = caps.defaultMemory.gibValue
    }

    func next() {
        sync()
        step = Step(rawValue: step.rawValue + 1)!
    }

    /// Copies the sliders and pickers into the options.
    func sync() {
        let caps = Caps(host: library.host, memoryInUse: RunningVMs.memoryInUse())
        o.cpu = cpu == caps.defaultCPU ? nil : cpu
        o.memory = Int(memoryGiB) == Int(caps.defaultMemory.gibValue) ? nil : .gib(UInt64(memoryGiB))
        o.disk = .gib(UInt64(diskGiB))
        if let p = DisplayPreset.all.first(where: { $0.id == displayID }) { o.display = "\(p.width)x\(p.height)@\(p.ppi)" } else { o.display = nil }
        if !useRegion { o.locale = nil; o.timezone = nil; o.languages = nil; o.units = nil }
        o.drives = customDrives && !driveRefs.isEmpty ? driveRefs.map { $0.uuid ?? $0.name } : nil
    }

    func runPreview() {
        guard step == .review else { return }
        sync()
        previewing = true
        startError = nil
        let args = o.arguments(dryRun: true)
        Task {
            preview = await CLI.run(args)
            previewing = false
        }
    }

    static func overrideNeeded(_ out: String) -> String? {
        for r in ["cpu", "memory", "disk", "display"] where out.contains("--override \(r)") { return r }
        return nil
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = URL(fileURLWithPath: o.parent)
        p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { o.parent = u.path }
    }

    func create() {
        sync()
        let logDir = Paths.vmacHome.appendingPathComponent("logs")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let log = logDir.appendingPathComponent("create-\(o.name)-\(stamp).log")
        var env: [String: String] = [:]
        if !password.isEmpty { env[CreateOptions.passwordEnv] = password }
        do {
            let pid = try Spawner.detached([CLI.executable] + o.arguments(), log: log.path, environment: env)
            let path = URL(fileURLWithPath: o.parent).appendingPathComponent(o.name).path
            library.creations.append(CreationJob(name: o.name, path: path, log: log, pid: pid))
            library.pendingSelect = path
            dismiss()
        } catch {
            startError = (error as? VMacError)?.message ?? error.localizedDescription
        }
    }
}
