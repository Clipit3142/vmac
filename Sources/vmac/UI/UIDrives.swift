import AppKit
import SwiftUI
import VMacCore

/// The drives a VM puts new disks on, highest priority first (`storage.drives`, `vmac disk drives`).
/// Grab a card (the ≡ handle shows where) and move it up or down: it follows the pointer and the others
/// slide out of its way. Arrows, sort buttons, Add and remove animate the same way. Not custom means
/// automatic: the storage pool, fastest first. A custom list may be empty (every drive removed).
struct DriveRankList: View {
    @Binding var refs: [DriveRef]
    /// The VM has its own list (`storage.driveMode` custom); otherwise it's automatic.
    @Binding var custom: Bool
    /// Every mounted drive.
    let drives: [Drive]
    /// What automatic means right now (the pool, fastest first).
    let automatic: [Drive]
    /// Shown when every drive has been removed.
    var emptyWarning = "No drives selected. This VM won't start, and can't get new disks, until you add one below."

    @State private var dragKey: String?
    @State private var dragOffset: CGFloat = 0
    @State private var lastTarget: Int?
    /// The card just dropped: it stays above the others until it has landed.
    @State private var settlingKey: String?

    static let cardHeight: CGFloat = 72
    static let spacing: CGFloat = 8
    var step: CGFloat { Self.cardHeight + Self.spacing }
    let motion = Animation.spring(response: 0.32, dampingFraction: 0.82)

    var isCustom: Bool { custom }
    var shown: [DriveRef] { isCustom ? refs : automatic.map(DriveRef.init) }
    var others: [Drive] { DriveSort.speed.sorted(drives).filter { d in !shown.contains { $0.refers(to: d) } } }

    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { isCustom }, set: { on in
                guard on != isCustom else { return }
                withAnimation(motion) {
                    refs = on ? automatic.map(DriveRef.init) : []
                    custom = on
                }
            })) {
                Text("Choose and rank drives")
                Text(isCustom ? "New disks go on drive 1 while it has room, then drive 2, and so on. Drag a drive to change its place."
                              : "Automatic: every drive in the storage pool, fastest first. Drag or sort to choose your own order.")
            }
            HStack(spacing: 6) {
                Text("Sort by").foregroundStyle(.secondary)
                ForEach(DriveSort.allCases, id: \.self) { by in
                    Button(by.title) { withAnimation(motion) { sort(by) } }
                        .help("Order the drives by \(by.title.lowercased()); you can rearrange them afterwards")
                }
                Spacer()
            }
            .controlSize(.small)
            if isCustom && refs.isEmpty {
                Label(emptyWarning, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .transition(.opacity)
            }
            if !shown.isEmpty { ranked }
            ForEach(others, id: \.volumeUUID) { d in
                DriveCard(rank: nil, ref: DriveRef(d), drive: d, style: .unused) {
                    Button("Add") { withAnimation(motion) { add(d) } }
                        .disabled(d.diskProblem() != nil)
                        .help(d.diskProblem().map { "Can't hold VM disks: \($0)" } ?? "Use this drive for new disks (last in the order)")
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            Text("Existing disks stay where they are; Move Disks To… moves them. Drives that aren't connected are skipped.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The ranked cards, each placed at an explicit height in one stack. A card's position is one value
    /// (its slot plus any drag), so a drop animates straight from where it was let go to its new slot.
    var ranked: some View {
        let list = shown
        let source = dragKey.flatMap { k in list.firstIndex { key($0) == k } }
        let target = source.map { target(from: $0, count: list.count) }
        return ZStack(alignment: .top) {
            ForEach(Array(list.enumerated()), id: \.element) { i, ref in
                let dragging = i == source
                let onTop = dragging || key(ref) == settlingKey
                DriveCard(rank: rank(of: i, source: source, target: target), ref: ref, drive: ref.resolve(in: drives),
                          style: dragging ? .lifted : (isCustom ? .ranked : .automatic), solid: onTop) {
                    HStack(spacing: 2) {
                        Button { withAnimation(motion) { move(i, by: -1) } } label: { Image(systemName: "chevron.up") }
                            .disabled(i == 0).help("Higher priority")
                        Button { withAnimation(motion) { move(i, by: 1) } } label: { Image(systemName: "chevron.down") }
                            .disabled(i == list.count - 1).help("Lower priority")
                        if isCustom {
                            Button { withAnimation(motion) { _ = refs.remove(at: i) } } label: { Image(systemName: "minus.circle") }
                                .help(refs.count == 1 ? "Remove the last drive: the VM won't start until you add one"
                                                      : "Don't put new disks here (disks already on it stay)")
                        }
                        Image(systemName: "line.3.horizontal")
                            .font(.title3).foregroundStyle(dragging ? .primary : .secondary)
                            .frame(width: 28, height: 44)
                            .contentShape(Rectangle())
                            .pointerStyle(dragging ? .grabActive : .grabIdle)
                            .help("Drag to change the order")
                            .accessibilityHidden(true)
                    }
                    .buttonStyle(.borderless)
                }
                .frame(height: Self.cardHeight)
                .offset(y: CGFloat(i) * step + offset(of: i, source: source, target: target))
                .zIndex(onTop ? 1 : 0)
                // The dragged card follows the pointer exactly; the others glide.
                .animation(dragging ? nil : motion, value: target)
                .gesture(drag(ref, index: i, count: list.count))
                .accessibilityAction(named: "Move up") { withAnimation(motion) { move(i, by: -1) } }
                .accessibilityAction(named: "Move down") { withAnimation(motion) { move(i, by: 1) } }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(height: max(0, CGFloat(list.count) * step - Self.spacing), alignment: .top)
        .padding(.vertical, 4)
    }

    // MARK: dragging

    func drag(_ ref: DriveRef, index i: Int, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { g in
                if dragKey == nil {
                    customize()
                    dragKey = key(ref)
                    lastTarget = i
                }
                // Keep the card within the list, with a little give at the ends.
                let lo = -CGFloat(i) * step - step / 3, hi = CGFloat(count - 1 - i) * step + step / 3
                dragOffset = min(hi, max(lo, g.translation.height))
                let t = target(from: i, count: count)
                if t != lastTarget {
                    lastTarget = t
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            .onEnded { _ in
                guard let k = dragKey, let s = refs.firstIndex(where: { key($0) == k }) else { endDrag(); return }
                let t = target(from: s, count: refs.count)
                // Its new slot plus no offset is one y value animated from where it was let go (the others
                // already sit at their new y); it stays on top until it has landed.
                settlingKey = k
                withAnimation(motion) {
                    let r = refs.remove(at: s)
                    refs.insert(r, at: t)
                    endDrag()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if settlingKey == k && dragKey == nil { settlingKey = nil }
                }
            }
    }

    func endDrag() { dragKey = nil; dragOffset = 0; lastTarget = nil }

    func target(from s: Int, count: Int) -> Int {
        min(count - 1, max(0, s + Int((dragOffset / step).rounded())))
    }

    /// Where a card sits while another is dragged from `source` toward `target`.
    func offset(of i: Int, source: Int?, target: Int?) -> CGFloat {
        guard let s = source, let t = target else { return 0 }
        if i == s { return dragOffset }
        if s < t, i > s, i <= t { return -step }
        if s > t, i >= t, i < s { return step }
        return 0
    }

    /// The rank a card will have if the drag ends now.
    func rank(of i: Int, source: Int?, target: Int?) -> Int {
        guard let s = source, let t = target else { return i + 1 }
        if i == s { return t + 1 }
        if s < t, i > s, i <= t { return i }
        if s > t, i >= t, i < s { return i + 2 }
        return i + 1
    }

    // MARK: editing

    func key(_ r: DriveRef) -> String { r.uuid ?? "name:" + r.name }

    /// Makes the list editable (from the automatic order) before changing it.
    func customize() {
        guard !custom else { return }
        refs = automatic.map(DriveRef.init)
        custom = true
    }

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
}

/// One drive: rank, name, kind, speed, capacity and how full it is.
struct DriveCard<Controls: View>: View {
    enum Style { case ranked, automatic, lifted, unused }

    let rank: Int?
    let ref: DriveRef
    let drive: Drive?
    let style: Style
    /// Opaque while it's above other cards (dragged, or landing after a drop) so they don't show through.
    var solid = false
    @ViewBuilder let controls: () -> Controls

    init(rank: Int?, ref: DriveRef, drive: Drive?, style: Style, solid: Bool = false, @ViewBuilder controls: @escaping () -> Controls) {
        self.rank = rank; self.ref = ref; self.drive = drive; self.style = style; self.solid = solid; self.controls = controls
    }

    var icon: String {
        guard let d = drive else { return "externaldrive.badge.xmark" }
        if d.diskProblem() != nil { return "externaldrive.badge.exclamationmark" }
        return d.isInternal ? "internaldrive" : "externaldrive"
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(rank == nil ? Color.secondary.opacity(0.15) : Color.accentColor.opacity(style == .automatic ? 0.45 : 1))
                Text(rank.map(String.init) ?? "–").font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(rank == nil ? Color.secondary : Color.white)
                    .contentTransition(.numericText())
            }
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)
            Image(systemName: icon).font(.title2).frame(width: 30).foregroundStyle(drive == nil ? .red : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(drive?.name ?? ref.name).fontWeight(.medium)
                    if let d = drive { Text("\(d.kindLabel) · \(d.fileSystem.uppercased())").font(.caption).foregroundStyle(.secondary) }
                }
                .lineLimit(1)
                if let d = drive {
                    ProgressView(value: Double(d.total.bytes - min(d.total.bytes, d.available.bytes)), total: Double(max(1, d.total.bytes)))
                        .frame(maxWidth: 260)
                        .tint(d.usable < .gib(20) ? .orange : .accentColor)
                        .accessibilityLabel("Space used")
                    Text(d.diskProblem().map { "Can't hold VM disks: \($0)" } ?? "\(d.usable.description) usable of \(d.total.description) · \(d.speedLabel)")
                        .font(.caption).monospacedDigit().lineLimit(1)
                        .foregroundStyle(d.diskProblem() == nil ? Color.secondary : Color.orange)
                } else {
                    Text("Not connected; skipped until it is").font(.caption).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 8)
            controls()
        }
        .padding(.horizontal, style == .unused ? 0 : 10)
        .padding(.vertical, style == .unused ? 2 : 0)
        .frame(maxHeight: .infinity)
        .background {
            if style != .unused {
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                shape.fill(Color(nsColor: .windowBackgroundColor)).opacity(solid ? 1 : 0)
                    .overlay(shape.fill(.quaternary.opacity(0.6)))
                    .overlay(shape.strokeBorder(Color.accentColor.opacity(style == .lifted ? 0.6 : 0), lineWidth: 1))
                    .shadow(color: .black.opacity(style == .lifted ? 0.28 : 0), radius: style == .lifted ? 12 : 0, y: style == .lifted ? 6 : 0)
            }
        }
        .scaleEffect(style == .lifted ? 1.025 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.75), value: style == .lifted)
        .animation(.easeOut(duration: 0.25), value: solid)
        .opacity(style == .unused ? 0.85 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(rank.map { "Priority \($0): \(drive?.name ?? ref.name)" } ?? "Not used: \(drive?.name ?? ref.name)")
    }
}
