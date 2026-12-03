import AppKit
import SwiftUI
import VMacCore

struct LibraryView: View {
    @Environment(VMLibrary.self) private var library

    var body: some View {
        @Bindable var library = library
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            if let vm = library.selected {
                VMDetail(vm: vm).id(vm.id)
            } else {
                ContentUnavailableView {
                    Label("No VMs", systemImage: "macwindow.on.rectangle")
                } description: {
                    Text("Create one here or with `vmac create <name>` in Terminal.")
                } actions: {
                    Button("New VM…") { library.showNewVM = true }
                }
            }
        }
        .sheet(isPresented: $library.showNewVM) { NewVMSheet() }
        .sheet(item: $library.cloning) { CloneSheet(vm: $0) }
        .onAppear { library.startPolling() }
    }
}

// MARK: sidebar

struct Sidebar: View {
    @Environment(VMLibrary.self) private var library

    var body: some View {
        @Bindable var library = library
        List(selection: $library.selection) {
            if !library.creations.filter({ !$0.finished || $0.failed }).isEmpty {
                Section("Creating") {
                    ForEach(library.creations.filter { !$0.finished || $0.failed }) { CreationRow(job: $0) }
                }
            }
            Section("Virtual Machines") {
                ForEach(library.items) { vm in
                    VMRow(vm: vm).tag(vm.id)
                        .contextMenu {
                            Button("Start") { vm.start(window: false) }.disabled(!vm.canStart)
                            Button("Start in Window") { vm.start(window: true) }.disabled(!vm.canStart)
                            Button("Show Window") { vm.showWindow() }.disabled(!vm.isRunning)
                            Button(vm.stopLabel) { vm.stop() }.disabled(!vm.isRunning)
                            Divider()
                            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem {
                Button { library.showNewVM = true } label: { Label("New VM", systemImage: "plus") }
                    .help("Create a new VM (⌘N)")
            }
        }
    }
}

struct VMRow: View {
    let vm: VMItem

    var body: some View {
        HStack(spacing: 10) {
            Thumbnail(image: vm.thumbnail, state: vm.state)
                .frame(width: 64, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(vm.draft.name).font(.headline).lineLimit(1)
                    if vm.isDirty { Circle().fill(.secondary).frame(width: 6, height: 6).help("Unsaved changes") }
                }
                StateLabel(state: vm.state, busy: vm.activity?.running == true ? vm.activity?.label : nil)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct CreationRow: View {
    let job: CreationJob

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.name).font(.headline)
                Spacer()
                if job.failed { Image(systemName: "xmark.octagon.fill").foregroundStyle(.red) }
            }
            if let p = job.progress, !job.finished { ProgressView(value: p).controlSize(.small) }
            else if !job.finished { ProgressView().progressViewStyle(.linear).controlSize(.small) }
            Text(job.failed ? "Failed: \(job.lastLine)" : job.lastLine)
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button("Show Log") { NSWorkspace.shared.open(job.log) }
            if job.finished { Button("Dismiss") { VMLibrary.shared.creations.removeAll { $0.id == job.id } } }
        }
    }
}

struct Thumbnail: View {
    let image: NSImage?
    let state: VMState

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.quaternary)
            if let img = image {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: state == .suspended ? "moon.zzz" : "desktopcomputer")
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}

struct StateLabel: View {
    let state: VMState
    var busy: String?

    var body: some View {
        HStack(spacing: 4) {
            if let b = busy {
                ProgressView().controlSize(.mini)
                Text(b)
            } else {
                Image(systemName: state.symbol).foregroundStyle(color)
                Text(state.label)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    var color: Color {
        switch state {
        case .running: .green
        case .paused, .starting, .stopping: .orange
        case .suspended: .indigo
        case .broken, .notInstalled, .notSetUp: .red
        case .stopped: .secondary
        }
    }
}

// MARK: detail

enum SettingsTab: String, CaseIterable, Identifiable {
    case overview, general, hardware, macos, snapshots, performance, advanced
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .general: "General"
        case .hardware: "Hardware"
        case .macos: "macOS"
        case .snapshots: "Snapshots"
        case .performance: "Performance"
        case .advanced: "Advanced"
        }
    }

    /// A tab by name, any case, also a Hardware subsection ("storage", "network") and the tab names used before
    /// the sections were regrouped (Storage, Region, Guest).
    static func parse(_ s: String) -> (tab: SettingsTab, pane: HardwarePane?)? {
        let k = s.lowercased()
        if let t = SettingsTab(rawValue: k) { return (t, nil) }
        if let p = HardwarePane(rawValue: k) { return (.hardware, p) }
        switch k {
        case "region", "guest", "os": return (.macos, nil)
        case "cpu", "memory": return (.hardware, .compute)
        case "sound", "input", "audio": return (.hardware, .devices)
        default: return nil
        }
    }
}

struct VMDetail: View {
    @Bindable var vm: VMItem
    @Environment(VMLibrary.self) private var library

    var body: some View {
        @Bindable var library = library
        VStack(spacing: 0) {
            if let err = vm.loadError {
                ContentUnavailableView("Can't read vmac.json", systemImage: "exclamationmark.triangle", description: Text(err))
            } else {
                TabView(selection: $library.tab) {
                    OverviewTab(vm: vm).tabItem { Text(SettingsTab.overview.title) }.tag(SettingsTab.overview)
                    GeneralTab(vm: vm).tabItem { Text(SettingsTab.general.title) }.tag(SettingsTab.general)
                    HardwareTab(vm: vm).tabItem { Text(SettingsTab.hardware.title) }.tag(SettingsTab.hardware)
                    MacOSTab(vm: vm).tabItem { Text(SettingsTab.macos.title) }.tag(SettingsTab.macos)
                    SnapshotsTab(vm: vm).tabItem { Text(SettingsTab.snapshots.title) }.tag(SettingsTab.snapshots)
                    PerformanceTab(vm: vm).tabItem { Text(SettingsTab.performance.title) }.tag(SettingsTab.performance)
                    AdvancedTab(vm: vm).tabItem { Text(SettingsTab.advanced.title) }.tag(SettingsTab.advanced)
                }
                .padding(.top, 8)
                StatusBar(vm: vm)
            }
        }
        .background(WindowTitle(title: vm.draft.name, subtitle: vm.state.label))
        .toolbar { VMToolbar(vm: vm) }
    }
}

struct VMToolbar: ToolbarContent {
    let vm: VMItem

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if vm.isRunning {
                Button { vm.showWindow() } label: { Label("Show Window", systemImage: "macwindow") }
                    .help("Show the VM in a window (⌘O)")
                    .disabled(vm.isBusy)
                Button { vm.stop() } label: {
                    Label(vm.stopLabel, systemImage: vm.saved.performance.stopAction == .suspend ? "moon.fill" : "stop.fill")
                }
                .help(vm.saved.performance.stopAction == .suspend ? "Save the session and stop (⌘.)" : "Shut the VM down (⌘.)")
                .disabled(vm.isBusy || vm.state == .stopping)
            } else {
                Button { vm.start(window: false) } label: {
                    Label(vm.state == .suspended ? "Resume" : "Start", systemImage: "play.fill")
                }
                .help(vm.saved.storage.hasNoDrives ? "No drives selected: add one in Hardware › Storage to start this VM"
                      : vm.state == .suspended ? "Resume the saved session (⌘R)" : "Start headless (⌘R)")
                .disabled(!vm.canStart)
            }
            Menu {
                Button("Start in Window") { vm.start(window: true) }.disabled(!vm.canStart)
                Button(vm.state == .paused ? "Resume" : "Pause") { vm.pauseOrResume() }.disabled(!vm.isRunning || vm.isBusy)
                Button("Shut Down") { vm.stop(shutdown: true) }.disabled(!vm.isRunning || vm.isBusy)
                Button("Force Stop") { vm.forceStop() }.disabled(!vm.isRunning)
                Divider()
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([vm.bundle.configURL]) }
                Button("Open Host Log") { NSWorkspace.shared.open(vm.bundle.hostLogURL) }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .help("More actions")
        }
    }
}

/// Bottom bar: what's running, what went wrong, and Save/Revert while there are edits.
struct StatusBar: View {
    @Bindable var vm: VMItem
    @State private var showLog = false

    var body: some View {
        let check = vm.check
        VStack(alignment: .leading, spacing: 6) {
            if let a = vm.activity {
                HStack(spacing: 8) {
                    if a.running { ProgressView().controlSize(.small) }
                    else { Image(systemName: a.failed ? "xmark.octagon.fill" : "checkmark.circle.fill").foregroundStyle(a.failed ? .red : .green) }
                    Text(a.running ? (a.lines.last ?? a.label) : (a.message.isEmpty ? a.label : a.message))
                        .lineLimit(3).textSelection(.enabled)
                    Spacer()
                    if !a.lines.isEmpty { Button(showLog ? "Hide Output" : "Output") { showLog.toggle() }.buttonStyle(.link) }
                    if !a.running { Button { vm.activity = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss") }
                }
                if showLog {
                    ScrollView {
                        Text(a.lines.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }
            if let n = vm.notice {
                HStack {
                    Image(systemName: "info.circle")
                    Text(n).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button { vm.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss")
                }
            }
            if vm.saved.storage.hasNoDrives && !vm.isDirty {   // while editing, the check below says it
                Label("No drives selected: this VM won't start until you add one in Hardware › Storage.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if vm.changedOnDisk {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text("vmac.json changed on disk while you were editing.")
                    Spacer()
                    Button("Load from Disk") { vm.revert() }
                }
            }
            if vm.isDirty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(check.errors, id: \.message) { e in
                            Label(e.message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                        }
                        ForEach(check.warnings, id: \.self) { w in
                            Label(w, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                        if check.errors.isEmpty && check.warnings.isEmpty {
                            Text("\(vm.changedKeys.count) unsaved change\(vm.changedKeys.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    Spacer()
                    Button("Revert") { vm.revert() }
                    Button("Save") { vm.save() }
                        .keyboardShortcut("s")
                        .buttonStyle(.borderedProminent)
                        .disabled(!check.ok)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, vm.isDirty || vm.activity != nil || vm.notice != nil || vm.changedOnDisk ? 10 : 0)
        .background(.bar)
    }
}

// MARK: shared pieces

/// Sets the hosting window's title (SwiftUI's navigationTitle doesn't reach a window made in AppKit).
struct WindowTitle: NSViewRepresentable {
    let title: String
    let subtitle: String
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        let t = title, s = subtitle
        DispatchQueue.main.async { v.window?.title = t; v.window?.subtitle = s }
    }
}

/// A form row label with a badge saying when the change takes effect.
struct SettingLabel: View {
    let title: String
    let key: String
    let vm: VMItem
    /// What the chosen value means, shown greyed under the name.
    var note: String?
    var noteTint: Color = .secondary

    init(_ title: String, key: String, vm: VMItem, note: String? = nil, noteTint: Color = .secondary) {
        self.title = title; self.key = key; self.vm = vm; self.note = note; self.noteTint = noteTint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title)
                if let p = vm.pending(key), changedOrFixed(p) { Badge(applies: p) }
            }
            if let n = note { InfoNote(n, tint: noteTint) }
        }
    }

    func changedOrFixed(_ p: ConfigRules.Applies) -> Bool {
        p == .create || vm.changedKeys.contains { $0 == key || $0.hasPrefix(key + ".") }
    }
}

struct Badge: View {
    let applies: ConfigRules.Applies

    var body: some View {
        let (text, color, help): (String, Color, String) = switch applies {
        case .create: ("set at creation", .secondary, "Fixed when the VM was created")
        case .nextStart: ("applies on restart", .orange, "The running VM keeps the old value until it starts again")
        case .guestSetup: ("apply to guest", .blue, "Reaches the guest with Apply to VM (vmac config apply)")
        case .now: ("", .clear, "")
        }
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .help(help)
    }
}

/// A searchable list in a popover, for long pickers (locales, time zones, layouts).
struct SearchPicker: View {
    let title: String
    let items: [RegionCatalog.Item]
    let selection: String
    let onPick: (String) -> Void
    @State private var open = false
    @State private var query = ""

    var body: some View {
        Button {
            open = true
        } label: {
            HStack {
                Text(items.first { $0.id == selection }?.name ?? selection).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
        }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                TextField("Search \(title)", text: $query)
                    .textFieldStyle(.roundedBorder).padding(8)
                List(filtered) { item in
                    Button {
                        onPick(item.id); open = false; query = ""
                    } label: {
                        HStack {
                            Text(item.name)
                            Spacer()
                            if item.name != item.id { Text(item.id).foregroundStyle(.secondary).font(.caption) }
                            if item.id == selection { Image(systemName: "checkmark") }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 340, height: 380)
        }
        .accessibilityLabel(title)
    }

    var filtered: [RegionCatalog.Item] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
    }
}

/// An ordered list of choices with add (searchable), remove and reorder.
struct OrderedChoices: View {
    let title: String
    let items: [RegionCatalog.Item]
    @Binding var values: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(values.enumerated()), id: \.offset) { i, v in
                HStack {
                    Text("\(i + 1).").foregroundStyle(.secondary).monospacedDigit()
                    Text(items.first { $0.id == v }?.name ?? v)
                    Spacer()
                    Button { values.swapAt(i, i - 1) } label: { Image(systemName: "arrow.up") }
                        .buttonStyle(.borderless).disabled(i == 0).help("Move up")
                    Button { values.remove(at: i) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).disabled(values.count == 1).help("Remove")
                }
            }
            SearchPicker(title: title, items: items.filter { !values.contains($0.id) }, selection: "Add…") { values.append($0) }
        }
    }
}

extension ByteSize {
    var gibValue: Double { Double(bytes) / Double(1 << 30) }
}
