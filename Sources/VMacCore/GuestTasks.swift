import Foundation

/// Work the guest has to do after a change made on the host while the VM was off (PLAN.md §4): format new
/// data disks, grow APFS containers into space added by `vmac disk grow`, re-apply region and host name
/// after a clone. Kept in .vmac/guest-tasks.json; the VM's host process runs it over SSH once the guest is
/// up after the next boot (and `vmac config apply` runs it on demand). Each step is idempotent.
public struct GuestTasks: Codable, Sendable, Equatable {
    /// Re-run the region and guest setup script (host name, region, defaults).
    public var setup = false
    /// Format data disks the guest hasn't formatted yet and link them into the home folder.
    public var disks = false
    /// Grow every APFS container into free space after it.
    public var grow = false

    public init(setup: Bool = false, disks: Bool = false, grow: Bool = false) {
        self.setup = setup; self.disks = disks; self.grow = grow
    }

    public var isEmpty: Bool { !setup && !disks && !grow }

    public var names: [String] {
        (setup ? ["re-apply region and host name"] : []) + (disks ? ["format new data disks"] : []) + (grow ? ["grow disks"] : [])
    }

    static func url(_ b: VMBundle) -> URL { b.dotDir.appendingPathComponent("guest-tasks.json") }

    public static func load(_ b: VMBundle) -> GuestTasks {
        (try? JSONFile.read(GuestTasks.self, from: url(b))) ?? GuestTasks()
    }

    /// Adds steps to the pending ones.
    public static func add(_ t: GuestTasks, to b: VMBundle) throws {
        var cur = load(b)
        cur.setup = cur.setup || t.setup
        cur.disks = cur.disks || t.disks
        cur.grow = cur.grow || t.grow
        try JSONFile.write(cur, to: url(b))
    }

    public static func clear(_ b: VMBundle) { try? FileManager.default.removeItem(at: url(b)) }

    /// One root script doing every pending step.
    public func script(_ cfg: VMConfig) -> String {
        var s = ""
        if disks || grow { s += Self.diskScript(cfg, format: disks, grow: grow) }
        if setup { s += GuestSetupScript.make(cfg) }
        return s.isEmpty ? "echo done\n" : s
    }

    /// Formats unformatted data disks as APFS with their label (matched by exact size), links them as
    /// ~/Storage, ~/Storage 2, … and/or grows APFS containers into new space.
    public static func diskScript(_ cfg: VMConfig, format: Bool, grow: Bool) -> String {
        let q = GuestSetupScript.q
        let labels = cfg.storage.guestLabels
        var s = """
        #!/bin/bash
        # vmac guest disk step: generated, idempotent, runs as root.
        set -u
        U=\(q(cfg.user.username))
        H=$(dscl . -read "/Users/$U" NFSHomeDirectory 2>/dev/null | awk '{print $2}'); H=${H:-/Users/$U}
        ok() { echo "ok   $*"; }

        """
        if format {
            s += """
            format_disk() {
              local label="$1" bytes="$2" link="$3" d sz found="" v
              if [ ! -d "/Volumes/$label" ]; then
                # Formatted but not mounted (e.g. a system restored from a snapshot hasn't seen it yet).
                for v in $(diskutil list | grep -oE 'disk[0-9]+s[0-9]+$'); do
                  if diskutil info "$v" 2>/dev/null | grep -qE "^ *Volume Name: +$label\\$"; then
                    diskutil mount "$v" >/dev/null 2>&1 && ok "mounted $label ($v)"; break
                  fi
                done
              fi
              if [ ! -d "/Volumes/$label" ]; then
                for d in $(diskutil list physical | awk '/^\\/dev\\/disk[0-9]+/ {print $1}'); do
                  diskutil list "$d" | grep -qE '^ +[1-9][0-9]*:' && continue      # already partitioned
                  sz=$(diskutil info -plist "$d" | plutil -extract TotalSize raw -o - - 2>/dev/null)
                  [ "$sz" = "$bytes" ] || continue
                  found=$d; break
                done
                if [ -n "$found" ] && diskutil eraseDisk APFS "$label" GPT "$found" >/dev/null 2>&1; then
                  chown "$U":staff "/Volumes/$label"; ok "formatted $label ($found)"
                else
                  echo "skip format $label (no empty disk of $bytes bytes)"; return
                fi
              else
                ok "data disk $label"
              fi
              for l in "$H"/Storage "$H"/Storage\\ *; do [ -L "$l" ] && [ "$(readlink "$l")" = "/Volumes/$label" ] && return; done
              if [ ! -e "$H/$link" ]; then ln -s "/Volumes/$label" "$H/$link" && chown -h "$U":staff "$H/$link" && ok "linked ~/$link"; fi
            }

            # Links to data disks that were removed.
            for l in "$H"/Storage "$H"/Storage\\ *; do
              [ -L "$l" ] || continue
              t=$(readlink "$l")
              case "$t" in /Volumes/*) ;; *) continue ;; esac
              [ -e "$t" ] || { rm -f "$l"; ok "removed link ~/${l##*/} (disk removed)"; }
            done

            """
            for (i, d) in cfg.storage.data.enumerated() {
                s += "format_disk \(q(labels[i])) \(d.size.bytes) \(q(i == 0 ? "Storage" : "Storage \(i + 1)"))\n"
            }
        }
        if grow {
            let mounts = ["/"] + labels.map { "/Volumes/\($0)" }
            s += """

            for mp in \(mounts.map(q).joined(separator: " ")); do
              [ -d "$mp" ] || continue
              store=$(diskutil info "$mp" 2>/dev/null | awk -F': *' '/APFS Physical Store/ {print $2; exit}')
              [ -n "$store" ] || continue
              before=$(diskutil info "$mp" | awk -F': *' '/Container Total Space/ {print $2; exit}')
              if out=$(diskutil apfs resizeContainer "$store" 0 2>&1); then
                ok "grew $mp container ($store): $before -> $(diskutil info "$mp" | awk -F': *' '/Container Total Space/ {print $2; exit}')"
              elif echo "$out" | grep -q -- -69519; then
                :   # no free space after it: this disk wasn't grown
              else
                echo "skip grow $mp ($store): $(echo "$out" | tail -1)"
              fi
            done

            """
        }
        return s
    }
}

extension StorageSpec {
    /// Guest volume names of the data disks: their label, made unique ("VMac Data", "VMac Data 2", …).
    public var guestLabels: [String] {
        var seen = Set<String>()
        return data.enumerated().map { i, d in
            var l = d.label ?? (i == 0 ? "VMac Data" : "VMac Data \(i + 1)")
            if seen.contains(l) { l = "\(l) \(i + 1)" }
            seen.insert(l)
            return l
        }
    }
}
