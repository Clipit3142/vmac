import SwiftUI
import UniformTypeIdentifiers
import VMacCore

/// The drives a VM puts new disks on, highest priority first (`storage.drives`, `vmac disk drives`).
/// Drag a row (or use its arrows) to rank it; the sort buttons write an order you can then rearrange.
/// An empty list means automatic: the storage pool, fastest first.
struct DriveRankList: View {
    @Binding var refs: [DriveRef]
    /// Every mounted drive.
    let drives: [Drive]
    /// What automatic means right now (the pool, fastest first).
    let automatic: [Drive]
    @State private var targeted: String?

    var isCustom: Bool { !refs.isEmpty }
    var shown: [DriveRef] { isCustom ? refs : automatic.map(DriveRef.init) }
    var others: [Drive] {
        DriveSort.speed.sorted(drives).filter { d in !shown.contains { $0.refers(to: d) } }
    }

    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { isCustom }, set: { refs = $0 ? automatic.map(DriveRef.init) : [] })) {
                Text("Choose and rank drives")
                Text(isCustom ? "New disks go on drive 1 while it has room, then drive 2, and so on."
                              : "Automatic: every drive in the storage pool, fastest first.")
            }
            HStack(spacing: 6) {
                Text("Sort by").foregroundStyle(.secondary)
                ForEach(DriveSort.allCases, id: \.self) { by in
                    Button(by.title) { sort(by) }
                        .help("Order the drives by \(by.title.lowercased()) (you can rearrange them afterwards)")
                }
                Spacer()
            }
            .controlSize(.small)
            ForEach(Array(shown.enumerated()), id: \.element) { i, ref in
                let d = ref.resolve(in: drives)
                DriveCard(rank: i + 1, ref: ref, drive: d, dimmed: !isCustom) {
                    if isCustom {
                        HStack(spacing: 2) {
                            Button { move(i, by: -1) } label: { Image(systemName: "chevron.up") }
                                .disabled(i == 0).help("Higher priority")
                            Button { move(i, by: 1) } label: { Image(systemName: "chevron.down") }
                                .disabled(i == shown.count - 1).help("Lower priority")
                            Button { refs.remove(at: i) } label: { Image(systemName: "minus.circle") }
                                .disabled(refs.count == 1).help("Don't put new disks here (disks already on it stay)")
                            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).padding(.leading, 6)
                                .accessibilityHidden(true)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .overlay(alignment: .top) {
                    if targeted == key(ref) { Rectangle().fill(Color.accentColor).frame(height: 2).offset(y: -5) }
                }
                .draggable(key(ref)) { DriveCard(rank: i + 1, ref: ref, drive: d, dimmed: false) { EmptyView() }.frame(width: 360).padding(8) }
                .dropDestination(for: String.self) { items, _ in
                    guard let k = items.first else { return false }
                    drop(k, before: i)
                    return true
                } isTargeted: { targeted = $0 ? key(ref) : (targeted == key(ref) ? nil : targeted) }
                .accessibilityAction(named: "Move up") { move(i, by: -1) }
                .accessibilityAction(named: "Move down") { move(i, by: 1) }
            }
            if !others.isEmpty {
                ForEach(others, id: \.volumeUUID) { d in
                    DriveCard(rank: nil, ref: DriveRef(d), drive: d, dimmed: true) {
                        Button("Add") { add(d) }
                            .disabled(d.diskProblem() != nil)
                            .help(d.diskProblem().map { "Can't hold VM disks: \($0)" } ?? "Use this drive for new disks (last in the order)")
                    }
                    .draggable(key(DriveRef(d))) { DriveCard(rank: nil, ref: DriveRef(d), drive: d, dimmed: false) { EmptyView() }.frame(width: 360).padding(8) }
                }
            }
            Text("Existing disks stay where they are; Move Disks To… moves them. Drives that aren't connected are skipped.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func key(_ r: DriveRef) -> String { r.uuid ?? "name:" + r.name }

    /// Makes the list editable (from the automatic order) before changing it.
    func customize() { if refs.isEmpty { refs = automatic.map(DriveRef.init) } }

    func sort(_ by: DriveSort) {
        customize()
        let connected = by.sorted(refs.compactMap { $0.resolve(in: drives) })
        refs = connected.map(DriveRef.init) + refs.filter { $0.resolve(in: drives) == nil }
    }

    func move(_ i: Int, by step: Int) {
        customize()
        let j = i + step
        guard refs.indices.contains(i), refs.indices.contains(j) else { return }
        refs.swapAt(i, j)
    }

    func add(_ d: Drive) {
        customize()
        guard d.diskProblem() == nil, !refs.contains(where: { $0.refers(to: d) }) else { return }
        refs.append(DriveRef(d))
    }

    /// A row dropped onto row `i`: it takes that place (a drive from "not used" joins the list there).
    func drop(_ k: String, before i: Int) {
        customize()
        if let from = refs.firstIndex(where: { key($0) == k }) {
            let r = refs.remove(at: from)
            refs.insert(r, at: min(i, refs.count))
        } else if let d = drives.first(where: { key(DriveRef($0)) == k }), d.diskProblem() == nil {
            refs.insert(DriveRef(d), at: min(i, refs.count))
        }
    }
}

/// One drive: rank, name, kind, speed, capacity and how full it is.
struct DriveCard<Controls: View>: View {
    let rank: Int?
    let ref: DriveRef
    let drive: Drive?
    let dimmed: Bool
    @ViewBuilder let controls: () -> Controls

    var icon: String {
        guard let d = drive else { return "externaldrive.badge.xmark" }
        if d.diskProblem() != nil { return "externaldrive.badge.exclamationmark" }
        return d.isInternal ? "internaldrive" : "externaldrive"
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(rank == nil ? Color.secondary.opacity(0.15) : Color.accentColor.opacity(dimmed ? 0.35 : 1))
                Text(rank.map(String.init) ?? "–").font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(rank == nil ? Color.secondary : Color.white)
            }
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
            Image(systemName: icon).font(.title2).frame(width: 28).foregroundStyle(drive == nil ? .red : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(drive?.name ?? ref.name).fontWeight(.medium)
                    if let d = drive { Text("\(d.kindLabel) · \(d.fileSystem.uppercased())").font(.caption).foregroundStyle(.secondary) }
                }
                if let d = drive {
                    ProgressView(value: Double(d.total.bytes - min(d.total.bytes, d.available.bytes)), total: Double(max(1, d.total.bytes)))
                        .frame(maxWidth: 260)
                        .tint(d.usable < .gib(20) ? .orange : .accentColor)
                        .accessibilityLabel("Space used")
                    Text("\(d.usable.description) usable of \(d.total.description) · \(d.speedLabel)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    if let p = d.diskProblem() { Text("Can't hold VM disks: \(p)").font(.caption).foregroundStyle(.orange) }
                } else {
                    Text("Not connected; skipped until it is").font(.caption).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 8)
            controls()
        }
        .padding(.vertical, 2)
        .opacity(dimmed && rank == nil ? 0.8 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rank.map { "Priority \($0): \(drive?.name ?? ref.name)" } ?? "Not used: \(drive?.name ?? ref.name)")
    }
}
