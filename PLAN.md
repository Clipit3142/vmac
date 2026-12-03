# vmac: implementation plan (rev 2)

A Swift CLI (`vmac`) that creates and runs macOS virtual machines using Apple's Virtualization.framework (VZ).
It offers an optional native window, a fullscreen "takeover" mode, resource caps with overrides, multi-drive
storage, and a local automation API plus an MCP server so LLM agents can see and drive the VM.

Status (2026-12-01): **P1–P4 done** (QA'd by the user; follow-ups: ⌃⌥⌘ host shortcuts, external-monitor
takeover, faster `stop` after a drive loss); **P5 done** (screen/input API, OCR, typing, `cp`, `clipboard`, `exec --gui`, quick wins
R6/R7 and `start --timing`). See README "Status" and the P5 findings in §10. **P6 done** (`vmac mcp`,
`llm install`, strict scope; findings in §12). **P7 done** (`perf`, profiles, stop = suspend, `disk move`;
results in §12b). **P8 built** (`vmac ui` settings window; as built in §12a; waiting for hands-on QA).
**P9 done** (data disks, `disk grow`, `clone`/`create --from`, `share`, `start --without-data`; as built in §4).
**P10 done** (2026-12-02: `network: vmac` router, rules, forwards, `vmac net`; default for new VMs; as built in §7).
✅ = verified on this machine.

---

## 0. Decisions log

| # | Topic | Decision |
|---|---|---|
| D1 | Storage | Drives can be pooled (internal + external). vmac ranks them by speed and puts hot data on the fastest. Every disk is capped to the real free space of its drive (§4). |
| D2 | Headless screen/input | Use VZ's hidden internal APIs (`_VZVNCServer`, `_VZKeyboard`, `_VZScreenCoordinatePointingDevice`), with automatic public fallbacks (§1.3). |
| D3 | Credentials | `vmac create <name>` makes a **new folder** that holds everything for that VM. The default password is a random string saved in that folder (`credentials.json`, mode 0600). `--password` overrides it. User is `admin`. |
| D4 | sudo | Passwordless sudo is **opt-in** (`--sudo-nopasswd`). |
| D5 | Agent scope | An agent can control a VM only if the VM's folder is inside the agent's view: its working folder or below it ("forward only"). An agent inside the VM is confined to the VM (§8). |
| D6 | Region | Locale, languages, time zone, keyboard layout, units, hostname, plus the extras in §3.2. |
| D7 | Guest version | Latest macOS only (27+), which enables automated provisioning. |
| D8 | Config | JSON, no extra dependencies. |
| D9 | Caps | CPU, RAM, disk and display are capped to what the host can actually give, with an explicit override system (§5). |
| D10 | Networking | v1: Apple NAT. Later milestone: vmac's own userspace router in the host process (block host/LAN, allow/block lists, port forwards, no root), which becomes the default once stable (§7). |
| D11 | Drive spread | macOS boot disk on the fastest selected drive. Overflow becomes extra data disks on slower drives. The installer download goes to the slowest drive with room (§4). |
| D12 | Displays | One per VM (framework limit ✅). |
| D13 | Repo | Git initialized for this project. |

---

## 1. Ground truth and prior art

### 1.1 This machine
| Item | Value | Consequence |
|---|---|---|
| Host | Mac14,2, Apple M2 (4P+4E), **8 GB RAM**, macOS 27.2.1 | VZ max memory = 8 GB ✅. With caps (§5) the default max guest RAM is 6 GB; one VM at a time is realistic. |
| Internal drive ✅ | Apple Fabric SSD, **16.4 GB free**. Measured: 678 MB/s write, 2988 MB/s read, ~8.0K random 4K read IOPS | Too little room for a boot disk after the reserve; can still hold VM folders (config, keys, logs). |
| External drive ✅ | **SanDisk 3.2Gen1** USB flash drive (5 Gbps link, UAS), APFS volume `save`, **249.8 GB free**, empty. "Owners: Disabled". Measured: 104 MB/s write, 405 MB/s read, ~2.6K random 4K read IOPS | ✅ Unblocks install. Holds the IPSW + boot disk (ranking puts it second; internal lacks room). Expect slower installs and boots than internal. Flash drives can slow down under long sustained writes. Ownership is disabled, so file permissions there aren't enforced: keep VM folders (with `credentials.json`) on the internal drive and only disk images on the external one, or enable ownership. |
| Toolchain | Xcode 27.0, Swift 6.4, macOS 27 SDK | Swift 6 strict concurrency. |
| Latest image ✅ | macOS 27.2.1 (26B131), 25.6 GB; min 2 CPU / 4 GB | |
| Entitlement ✅ | `com.apple.security.virtualization` required (even for the catalog fetch). Ad-hoc signing works. | Build script signs every binary. |
| Provisioning ✅ | `VZMacGuestProvisioningOptions` (macOS 27): username, fullName, password, autoLogin, enablesRemoteLogin, applied on the first boot after restore | `admin` is created with no Setup Assistant. |
| Hidden APIs ✅ | `_VZVNCServer`, `_VZKeyboard.sendKeyEvents:`, `_VZScreenCoordinatePointingDevice.sendPointerEvents:`, `_VZScrollWheelEvent`, `_VZFramebufferView` all present | Host-side headless screen and input with no guest cooperation. |
| Drive detection ✅ | `diskutil info` / DiskArbitration expose Internal/External, Solid State, Protocol, free space | Automatic speed ranking (§4). |
| Other ✅ | 1 display max; save/restore state public (macOS 14+); virtio-fs automount tag; vmnet and bridged need restricted entitlements | |

### 1.2 What similar tools do (and what we take)
| Tool | Control surface | Taken into vmac |
|---|---|---|
| **Tart** (Cirrus Labs) | CLI. Per-VM **control socket**. `--vnc` (guest Screen Sharing) vs `--vnc-experimental` (VZ's hidden VNC server). `--no-graphics` uses activation policy `.prohibited`. **tart-guest-agent** inside macOS guests for `tart exec` and clipboard (in-house SPICE vdagent). **Softnet**: userspace packet filter with allow/block CIDR lists (longest prefix wins, block wins ties), `--net-softnet-expose EXT:INT` port forwards, JSON-RPC control fd. `--net-fd` raw-Ethernet-over-socket. Signals: SIGUSR1 suspend, SIGUSR2 graceful stop. | Per-VM socket. Hidden VNC as a frame backend. Guest agent over vsock for exec/clipboard/files. Softnet's allow/block rule semantics and `EXT:INT` forward syntax for the future router. The same signals. |
| **Lume** (trycua) | `lume serve` REST on `localhost:7777`: `/lume/vms`, `/vms/:name/run|stop|suspend`, `PATCH /vms/:name` for cpu/memory/disk/display, background IPSW pull with cancel, **named storage locations with a default** (`/lume/config/locations`). MCP via `lume serve --mcp` (list/run/stop/clone/create/resize/exec). `exec` is over SSH. Screenshots and input come from **cua computer-server**, an HTTP/WebSocket server *inside* the guest. | Resource-style API paths, PATCH for live config, cancellable background downloads, **storage locations** (→ `vmac storage`), MCP tool naming. We do screen and input host-side (no permission prompts in the guest) instead of an in-guest server. |
| UTM / VirtualBuddy | GUI apps; UTM has AppleScript; VirtualBuddy has a guest app for clipboard and shares | Confirms the guest-app pattern for clipboard and shares. |

### 1.3 Backend order (D2)
| Capability | 1st | 2nd | 3rd |
|---|---|---|---|
| Frames | In-process IOSurface from the VM view's layer tree | `_VZVNCServer` bound to loopback with a random password, plus a built-in RFB client | ScreenCaptureKit on the (hidden) VM window, which needs Screen Recording permission |
| Input | `_VZKeyboard` / `_VZScreenCoordinatePointingDevice` | Synthetic `NSEvent`s into an offscreen `VZVirtualMachineView` | — |
| Exec/files/clipboard | **vmac-agent** over vsock | SSH (key auth) over the network | — |

All hidden symbols live in the `VMacPrivate` module and are checked at runtime. `vmac doctor` prints the active backend for each.

---

## 2. Architecture

```
 user / LLM ── vmac (CLI) ──┐                         ┌── vmac mcp (stdio MCP server)
                            ▼  HTTP/JSON over unix    ▼
                     <vm>/.vmac/control.sock   (the socket IS the access capability)
                            │
 ┌──────────────── vmac host process (one per running VM, detached) ────────────────────┐
 │ VMController (VZVirtualMachine, VM queue)     AppKit: hidden | window | fullscreen   │
 │  Mac GPU (Metal) · Mac keyboard · trackpad + absolute pointer · NAT NIC · audio      │
 │  virtio-fs shares (opt-in) · vsock device · extra data disks across drives           │
 │ ControlServer · FrameSource · InputSink · OCR (Vision) · layout-aware typing        │
 │ StorageGuard (watches free space on every drive, pauses VM before host disk fills)  │
 │ AgentLink (vsock → vmac-agent in guest)        [later] vmac-net router (userspace)   │
 └───────────────────────────────────────────────────────────────────────────────────────┘
                            │ vsock (host-initiated only)
                    ┌───────▼────────┐
                    │ vmac-agent     │  LaunchDaemon (root) + LaunchAgent (GUI session)
                    │ inside guest   │  exec · files · clipboard · readiness · region apply
                    └────────────────┘
```

- `vmac start` re-execs itself as a detached host process (`posix_spawn` + `setsid`, logs to
  `<vm>/.vmac/host.log`) and waits for `ready`. `--foreground` stays attached. Over SSH (no GUI session) it runs
  headless only.
- Packaging: `VMac.app` (CLI binary inside, ad-hoc signed with the virtualization entitlement) in
  `~/Applications`, with a symlink at `~/.local/bin/vmac` (already on PATH). `vmac-agent` is a second arm64
  binary bundled in the app and copied into each guest during setup.
- Dependencies: `swift-argument-parser` only. HTTP server (Network.framework), RFB client, MCP JSON-RPC,
  and the agent protocol (length-prefixed JSON over vsock) are hand-written.

---

## 3. VM folder, config, region

### 3.1 Layout
`vmac create <name> [--in <parent>]` creates `<parent>/<name>/` (default parent: cwd). Everything for the VM
lives there except disks deliberately placed on other drives (§4), which are referenced by absolute path and
volume UUID.

```
<name>/
  vmac.json               # config (§3.3)
  credentials.json        # 0600 {username, password, sshKey}; random password by default (D3)
  .vmac/
    boot.img              # macOS disk (if this folder's drive is the fastest; else on another drive)
    aux.img  hardware-model.bin  machine-id.bin
    ssh/id_ed25519{,.pub}
    snapshots/<name>/     # clonefile copies (same drive as the disk they copy)
    state.vzvmsave        # while suspended
    control.sock  host.pid  host.log  console.log
  AGENTS.md  CLAUDE.md  .claude/skills/vmac/SKILL.md  .mcp.json   # via `vmac llm install`
```
Disks on other drives live at `<drive>/.vmac-storage.noindex/<vm-uuid>/data-N.img` (the `.noindex` suffix
keeps Spotlight out), with a back-reference file. All disk images get a Time Machine exclusion
(`tmutil addexclusion`, no sudo needed). On drives with ownership disabled, vmac refuses to put
`credentials.json` there and keeps the VM folder on an owned volume (`doctor` explains why).
Global state: `~/.vmac/registry.json` (VM index for humans' `vmac list`), `~/.vmac/storage.json` (drive
pool, §4), IPSW cache under the chosen cache drive.

### 3.2 Region and guest defaults (applied by vmac-agent after provisioning; `vmac config apply` re-applies)
- **Region (D6):** locale, languages and order, time zone (or `auto`), keyboard layouts (multiple), units,
  temperature, hostname.
- **More region ideas (each optional):** 24-hour clock, date format, first day of week, number and currency
  format, calendar system, Dictation/Siri language, NTP server, input-source switching shortcut.
- **Automation-friendly defaults** (on by default, because they make screens predictable for LLMs and OCR):
  autocorrect, smart quotes/dashes and auto-capitalize **off** (so typed text arrives exactly as sent),
  Reduce Motion and Reduce Transparency on, solid-color wallpaper, desktop icons hidden, notifications and
  Focus "Do Not Disturb" on, no sleep/screensaver/display sleep, auto-update off, Spotlight and Siri
  suggestions off, natural scrolling off, key repeat set, fixed scaled resolution, no "Welcome"/"What's
  New" dialogs. All are listed in `guest.*` and can be turned off with `--no-automation-defaults`.
- Appearance (light/dark/auto) and accent color.

### 3.3 `vmac.json`
```jsonc
{
  "name": "dev", "uuid": "…",
  "macos": { "build": "26B131" },                                 // create-only
  "cpu": 4, "memory": "4G",                                       // restart; capped (§5)
  "storage": {
    "boot":  { "size": "64G", "drive": "auto", "path": ".vmac/boot.img" },
    "data":  [{ "size": "200G", "drive": "T7", "label": "VMac Data" }],   // overflow volumes (D11)
    "sync": "full", "caching": "auto"
  },
  "display": { "width": 1920, "height": 1200, "ppi": 144, "autoResize": true },   // live
  "graphics": "metal",                                            // "metal" | "none" (agent/SSH only)
  "network": { "mode": "nat", "mac": "auto" },                    // "nat" | "none" | later "vmac" (§7)
  "audio": { "output": true, "input": false },
  "keyboard": "mac", "pointer": ["trackpad", "absolute"],
  "shares": [],                                                   // opt-in, read-only by default
  "clipboard": "off",                                             // "off" | "host-to-guest" | "both"
  "user": { "username": "admin", "fullName": "Admin", "autoLogin": true,
            "ssh": true, "sudoNoPassword": false },               // create-only
  "region": { "locale": "en_US", "languages": ["en-US"], "timezone": "auto",
              "keyboardLayouts": ["U.S."], "units": "metric", "temperature": "C",
              "clock24h": true, "firstWeekday": "monday", "hostname": "dev" },
  "guest": { "appearance": "light", "automationDefaults": true },
  "window": { "default": "headless", "captureSystemKeys": false, "inputMode": "shared" },
  "overrides": {}                                                 // §5
}
```

---

## 4. Storage pool and drives (D1, D11)

**Commands (modeled on Lume's storage locations):**
```
vmac storage list                    # every mounted drive: name, kind, protocol, fs, free, rank, in-pool?
vmac storage add <path|volume>       # add to pool (external drives OK)
vmac storage remove <volume>
vmac storage default <volume>        # preferred for new VMs
vmac storage bench [<volume>]        # optional 5-second sequential/random test, refines rank
```
`vmac create` uses the pool by default. `--drives T7,Internal` restricts the selection for one VM.

**Ranking** (DiskArbitration + IOKit, refined by `bench` when run):
1. Internal SSD (Apple Fabric / PCIe)
2. External Thunderbolt/USB4 SSD
3. External USB SSD
4. External HDD

Network volumes (SMB/NFS) and read-only volumes are excluded. Non-APFS volumes (exFAT/HFS+) don't support
sparse files or clones, so they can only hold the **IPSW cache**, never VM disks (or only with
`overrides.nonApfsDisks`, which fully allocates the disk).

**Placement:**
- **Boot disk** (macOS system and the admin user's home; must be one file) → fastest pooled drive whose free
  space covers it.
- **Overflow** → when the requested total exceeds that drive, the remainder becomes data disks on the next
  drives in rank order. The guest sees them as APFS volumes ("VMac Data", "VMac Data 2"), formatted on first
  boot by vmac-agent, with `~/Storage` symlinks.
- **IPSW download** → the *slowest* pooled drive with room (it's read once), deleted after install unless
  `--keep-ipsw`.
- **Snapshots** → next to their disk (clonefile is per-volume).

**Caps and safety:**
- Each disk's size is capped at its drive's **free space minus a host reserve** (default: the larger of
  10 GB or 5%, set with `vmac storage reserve`). Sparse images only take real space when written, so
  overcommitting is possible but needs an override.
- **StorageGuard** (host process) watches every drive a running VM uses. Below the reserve it **pauses the
  VM** and notifies (window banner + `/events` + macOS notification). A host disk running out mid-write
  would corrupt the guest.
- A missing external drive at `vmac start` gives a clear error naming it. `--without-data` boots with only
  the boot disk.
- `vmac disk grow <disk> <size>` grows an image and the guest container (APFS resize via agent).
  Shrinking is unsupported.

### Per-VM drive priority (after P11)
- `storage.drives` in vmac.json: the VM's drives, highest priority first, stored as `{name, uuid}` (a plain
  name string also works when written by hand), with `storage.driveMode` auto|custom. Auto (an empty list in
  older configs) = the storage pool, fastest first. Any mounted drive that can hold VM disks may be listed;
  disconnected ones are skipped and shown as such. Every drive may be removed (custom, empty list): that is
  warned about everywhere, and the VM may not start (`start`, `restart`, the host, the window's Start button)
  and `disk add` refuses without `--drive`, until a drive is added or it goes back to auto.
- Placement walks the list: the boot disk goes on the first drive with room for all of it, else the first that
  fits the minimum and the rest overflows onto the next drives in order; `disk add` takes the first with room.
  A disk image can't move or span drives while the VM runs, so "the next drive" applies to new disks; existing
  ones move with `disk move`.
- `create --drives A,B` saves its order; `--drive-order speed|free|capacity|name` sorts first. `vmac disk drives`
  shows the list (`--all` adds unused drives) and edits it: `set`, `add [--at N]`, `remove`, `move --to N`,
  `sort`, `auto`. Sorting writes the order once; it is not a live rule.
- Speed: a `vmac storage bench` measurement when there is one; otherwise, for Apple internal SSDs, a typical
  figure for the chip and capacity (`AppleSSD`, from published Blackmagic results; e.g. M2 256G about 1,580 MB/s
  because it has one NAND package, M5 about 6,300+), which also feeds the speed ranking. Measured on this
  M2 MacBook Air 512G: 3,143 MB/s read, 1,040 write, 13,565 random IOPS (the disk was nearly full).
- Settings window: a ranked drive list (Hardware › Storage; Hardware step of New VM) with drag and drop, arrow buttons
  (and VoiceOver actions), sort buttons, and per drive its kind, file system, speed (measured or estimated),
  capacity, usable space and a usage bar. Dragging moves the card itself (lifted, following the pointer) while
  the others spring out of its way and the rank badges update live; trackpad haptics mark each new slot.

### As built (P9)
- **Guest steps** (`.vmac/guest-tasks.json`): format new data disks, grow containers, re-apply setup (host
  name) after a clone. The host process runs them over SSH (as root, idempotent script) once the guest
  answers after a cold boot; `vmac config apply` runs them on demand; `disk list` shows what's pending.
  Snapshots carry the pending steps with them (a fresh clone's `clean` still renames it after a reset).
  vmac-agent over vsock would replace SSH here later.
- **Data disks** (`disk add SIZE [--drive] [--label]`, `disk remove`): placed like overflow disks (fastest
  pooled drive with room, capped at usable space). The guest erases the empty disk of the matching size as
  APFS with its label and links it as `~/Storage`, `~/Storage 2`, …; links to removed disks are cleaned up.
  `create --data` disks are formatted during provisioning.
- **Grow** (`disk grow DISK SIZE|+SIZE`) ✅: a macOS boot disk is [iBoot system container][main container]
  [RecoveryOS container]. The host moves the recovery container to the new end (4 KiB aligned, copied
  backwards when ranges overlap, old range hole-punched), rewrites both GPTs and the protective MBR, and
  reads everything back. A clonefile backup is restored on failure, and at the next build if a grow
  crashed. Checked on a clone of dev: `diskutil verifyDisk` OK on the host, guest container 62.8 → 80.0 GB
  with `diskutil apfs resizeContainer disk0s2 0`, and macOS Recovery still boots from the moved container.
- **Finding: data volumes are tied to the guest system that formatted them.** Internal APFS volumes in an
  Apple silicon guest are encrypted with keys in that system's keybag; after restoring a snapshot that
  predates the format, the volume shows "Encrypted: Yes" and won't mount (apfs_vek_get_aks_state fails).
  So restore/reset empty data disks newer than the snapshot (the confirmation says so) and the guest
  formats them again; clones of a snapshot leave such disks out. The host can't read data disk images
  either. (A USB mass-storage device would avoid this, at the cost of speed; not done.)
- **Clone** (`clone SRC NAME [--snapshot S] [--drive D]`, `create NAME --from SRC[:SNAP]` with hardware,
  display, profile, network, share and region options and a bigger `--disk`) ✅: clonefile on the same
  volume (1.7 s for dev), sparse copy otherwise; new machine ID, MAC, VM UUID, API token, host name; same
  credentials and SSH key; its own `clean` snapshot. A running or suspended source can only be cloned from
  a snapshot (its live disks are mid-session).
- **Shares** (`share list|add|remove`, hidden `share apply`) ✅: a running VM that started with at least one
  share gets changes live (`VZVirtioFileSystemDevice.share`), checked both ways; adding the first or
  removing the last share of a suspended VM is refused (device set changes, resume would fail).
- `start --without-data` attaches only the boot disk (refused for a suspended VM with data disks).

---

## 5. Resource caps and overrides (D9)

Caps are computed live from the host and from currently running VMs:

| Resource | Soft cap (default) | Hard limit (never overridable) |
|---|---|---|
| CPU | host cores − 1 (7 here); warns above P-cores (4) | VZ max (64) and host cores |
| Memory | host RAM − reserve (2 GB → **6 GB** here), minus RAM of VMs already running | VZ max (= host RAM, 8 GB) |
| Disk | drive free − reserve (§4) | sparse format limits |
| Display | largest attached host screen's native pixels (or 6016×3384 when headless) | 1 display; guest support |
| Running VMs | — | **2** (Apple EULA + framework) |
| Minimums | — | restore image: 2 CPU, 4 GB |

**Overrides:** for when a cap blocks something you want (for example more RAM for a heavy build, or a disk
bigger than current free space because you'll free space later).
```
vmac create big --memory 7G --override memory      # one-off
vmac config set memory=7G --override memory
"overrides": { "memory": true, "cpu": false, "disk": true, "display": false, "nonApfsDisks": false }
```
Each override prints what it risks ("host may swap heavily", "guest can fill drive, StorageGuard will pause
it"), is recorded in `vmac.json`, and shows in `vmac info` and `doctor`. Hard limits always error with the
exact limit and why.

---

## 6. CLI

Global: `--vm <name|path>` · `--json` · `-q/-v`. Sizes `4G`/`4096M`. Resolutions `1920x1200`,
`1920x1200@144`, `native`. Exit codes: 0 ok, 1 usage, 2 VM not found or out of scope, 3 wrong state,
4 guest unreachable, 5 timeout, 6 cap exceeded, 10+ VZ errors.

```
# lifecycle
vmac create <name> [--in DIR] [--cpu N] [--memory 4G] [--disk 64G] [--data 200G@T7]
                   [--drives A,B] [--display 1920x1200@144] [--password P] [--full-name F]
                   [--sudo-nopasswd] [--locale en_US] [--language en-US] [--timezone Europe/Rome]
                   [--keyboard-layout U.S.] [--hostname H] [--network nat|none] [--share PATH[:rw]]
                   [--no-audio] [--from <vm|snapshot>] [--keep-ipsw] [--override KEY]...
vmac start   [--window|--fullscreen|--headless] [--no-gpu] [--recovery] [--view-only] [--foreground]
vmac stop    [--force] [--timeout 60s]     vmac restart  vmac pause  vmac resume  vmac suspend
vmac status  [--watch]   vmac info   vmac list   vmac clone <src> <name>   vmac delete [--yes]

# window
vmac view [--fullscreen] [--view-only]   vmac hide   vmac fullscreen on|off   vmac input-mode shared|api|user

# screen + input
vmac screen shot [-o f.png] [--scale] [--max-width 1280] [--format png|jpeg] [--cursor]
vmac screen text [--region x,y,w,h]   vmac screen find "Continue"   vmac screen size
vmac screen wait --text T | --stable 1s | --change [--timeout 30s]   vmac screen watch [--fps 2]
vmac input click X Y [--right|--double] [--space shot|px|norm]   vmac input move X Y
vmac input drag X1 Y1 X2 Y2   vmac input scroll [X Y] --dy N   vmac input type "text"
vmac input key cmd+space   vmac input keys "cmd+space" "type:Terminal" "return"

# guest
vmac exec [--root] [--gui] -- cmd…   vmac ssh   vmac cp SRC vm:DST   vmac clipboard get|set
vmac open <url|app>

# config / storage / snapshots
vmac config show|get|set k=v…|edit|apply   vmac storage list|add|remove|default|reserve|bench
vmac disk grow <disk> <size>   vmac snapshot create|list|restore|delete <name>   vmac reset

# llm / ipsw / diagnostics
vmac mcp   vmac llm install [--global] [--claude] [--agents-md] [--mcp]   vmac llm prompt
vmac ipsw list|fetch|path|prune   vmac logs [--host|--console] [-f]   vmac doctor
vmac completion zsh|bash|fish
```

### As built (P11)

The full reference is generated from the CLI's help: [docs/CLI.md](docs/CLI.md) (`scripts/cli-reference.py`).

- **`--json` everywhere.** Commands that act on a VM take `--vm` and `--json`; the others (`create`, `clone`,
  `list`, `doctor`, `storage`, `ipsw`, `llm`, `completion`) take only `--json`. Changes print
  `{message, warnings?, notes?, details?}`; logs print an array, or JSON Lines with `--follow`; errors print
  `{"error": {code, message, hint}}` with the exit code. A command that asks for confirmation fails with a
  usage error under `--json` unless `--yes` is passed.
- **Exit codes** as above, plus 7 storage, 8 locked (input mode `user`), 11 I/O, and 64 for a mistyped
  command line (from the argument parser, always text). `vmac exec` passes the guest command's code through.
- **`config set`** rejects unknown keys; `key=null` clears an optional setting or resets it to the default.
- **`vmac completion zsh|bash|fish`.**
- **Discovery hardening.** A selector spelled like a path never falls back to a name search. The search below
  cwd skips automount, network and device mounts (opening `/home` wakes the automounter), visits at most
  20,000 folders, and gives up after 5 s: a cloud-synced folder (iCloud Desktop & Documents) can block
  `open()` for minutes, so the walk runs on its own thread. A registered VM of that name at or below cwd is
  used without walking.
- **Dropped from the spec above:** `-q/-v` (output is already terse; `--json` covers scripts),
  `status --watch` (`vmac ui` and `logs -f` cover it), `vmac open` (`vmac exec --gui -- open …` does it),
  `vmac fullscreen on|off` (`vmac view --fullscreen` / `vmac hide`, ⌃⌥⌘F).

**Resolving the VM (forward only, D5):** `--vm <path>` (must be at or below cwd for agent sessions, see §8) →
`$VMAC_VM` → cwd is a VM folder → exactly one VM folder found *below* cwd (bounded depth 6, skips `.git`,
`node_modules`, `Library`, hidden folders except `.vmac`) → otherwise error listing the candidates found
below. Humans can also use `--vm <name>` from the registry. That name lookup is disabled when
`VMAC_SCOPE=strict`, which the MCP server and the skill set.

---

## 7. Networking (D10)

**v1: Apple NAT (`VZNATNetworkDeviceAttachment`).** Internet works with no setup. Guest IP comes from
`/var/db/dhcpd_leases` by MAC. Caveat, documented and shown in `doctor`: a NAT guest can reach your Mac's
non-loopback services (e.g. a dev server bound to 0.0.0.0, SMB if File Sharing is on) and LAN devices.
vmac's own API is unix-socket only, so the guest can never reach it. `network: none` gives full isolation
(the agent still works over vsock).

**Later milestone: `network: vmac` (userspace router in the host process).** Your "API on the real system"
idea, the same design as Lima user-v2/gvproxy, Docker's vpnkit, and passt:
- VZ `VZFileHandleNetworkDeviceAttachment` hands raw Ethernet frames to the host process over a socketpair
  (the same mechanism as Tart `--net-fd`).
- The host process runs a minimal stack: ARP, DHCP server, DNS forwarder, IPv4, ICMP echo, UDP, TCP
  (terminated in the host and re-opened as real sockets via Network.framework).
- **Policy:** default blocks the host and RFC1918/link-local/LAN, allows the internet. Allow/block lists by
  CIDR *and* domain (DNS-aware), Softnet's precedence (longest prefix, block wins ties). Port forwards
  `--forward 8080:80`. Per-VM traffic log. Live updates via `vmac net allow|block|forward|log`.
- No root, no entitlement. Guest traffic is attributed to the vmac process, so host firewalls like Little
  Snitch apply.
- Becomes the default network mode once stable, at which point "agent inside the VM is confined to it" also
  holds for the network.

Not possible: bridged mode (needs Apple-granted `com.apple.vm.networking`). It stays in config but is
refused unless the binary carries that entitlement.

### As built (P10)
- **Where:** `Sources/VMacCore/Net/`: `Packets` (Ethernet/ARP/IPv4/UDP/TCP/ICMP), `DHCPDNS`, `NetPolicy`,
  `TCPFlow`, `PortForward`, `NetRouter`. `VMRunner(bundle:config:drives:)` makes the router for mode
  `vmac`; it starts with the VM (boot or restore) and stops with it. One serial queue, plain BSD sockets
  and GCD sources (no Network.framework: per-flow backpressure is simpler with fds).
- **Link:** `VZFileHandleNetworkDeviceAttachment` on a `SOCK_DGRAM` socketpair (1 MB send / 4 MB receive
  buffers), MTU 1500. Frames to the guest that hit ENOBUFS queue and retry every 0.5 ms; TCP stops
  sending while the queue holds more than 64 frames.
- **Addresses:** guest 10.233.233.2 (fixed, one guest per router), gateway/DHCP/DNS .1, this Mac's
  loopback as .254 = `host.vmac.internal` (always resolves; connecting needs `allow host`). Router MAC
  02:76:6d:61:63:01. IPv6 frames are dropped and AAAA lookups answered empty.
- **TCP:** terminated in the router. A guest SYN is checked, then a non-blocking `connect()`; the SYN-ACK
  goes out only once the real connection is up (refused/unreachable/20 s → RST, so failures are fast).
  MSS 1460, window scaling (shift 3) when the guest offers it, no SACK/timestamps. In-order receive
  (out-of-order is dropped and re-acked), go-back-N resend with RTO 0.3 s doubling to 8 s, fast resend on
  3 duplicate ACKs, zero-window probes. 1 MB host→guest and 256 KB guest→host buffers; the advertised
  window shrinks when the host socket is full, and host reads pause when the guest is slow.
- **UDP:** one host socket per guest source port; replies only from addresses the guest sent to (and that
  the rules allow). Idle flows close after 120 s. Big replies are IP-fragmented to the guest.
- **DNS:** queries to .1:53 are checked against name rules (blocked → NXDOMAIN; a blocked name anywhere in
  the CNAME chain also counts), forwarded to `/etc/resolv.conf`'s nameservers (re-read every 5 s, 2 s
  timeout, 3 tries), and the A answers fill a name cache (≥ 1 hour per entry) that connection checks use.
- **Ping:** unprivileged `SOCK_DGRAM`/`IPPROTO_ICMP` socket; replies matched by address, id and sequence.
- **Policy** (`NetPolicy`): built-in allow 0/0, guarded blocks for LAN ranges, reserved ranges and this
  Mac's addresses (rescanned every 30 s). Longest prefix wins; a rule for exactly a built-in range replaces
  it; name rules beat address rules except the guarded blocks; most specific name wins, block wins ties.
- **Forwards:** listening sockets (127.0.0.1 unless a bind address is given) whose connections become
  router-initiated TCP connections to the guest port, from the gateway address. vmac's own SSH uses the
  same path through a unix socket (`.vmac/ssh.sock`, or `/tmp/vmac-<uid>/<uuid>-ssh.sock` for long paths)
  with `ProxyCommand=nc -U` and `HostKeyAlias=vmac-guest`; `GuestSSH.endpoint` picks NAT or socket.
- **Live changes:** `POST /v1/net` with the new `NetworkSpec`; open connections the new rules block are
  reset; forwards are added/removed. `GET /v1/net` gives counters. `config set` and the settings window
  push the same way.
- **Log:** `.vmac/net.log`, rotated at 5 MB: allow/close (bytes, duration)/block (rate-limited per
  destination to once per 10 s)/dns/forward/rules lines.

Results on a clone of `dev` (`create --from dev:clean --network vmac`): DHCP and SSH up 27 s after start;
first-boot guest steps ran over the socket; `example.com` 200; this Mac's LAN address refused (logged
`host`); `host.vmac.internal` refused, then served after `allow host`; `block internet` + `allow
example.com` → example.com and www.example.com 200, apple.com and 1.1.1.1 refused; changing rules reset
28 open connections; forward 18080 → guest `nc -l 8000` worked; ping 1.1.1.1 ok; suspend + resume kept
networking (new router, guest keeps its lease). Throughput: download 25.6 MB/s vs 24.5 on the host (line
limit), upload 21.5 vs 32.5 MB/s, local host→guest 390 MB/s. Not run: a fresh `vmac create` install with
the router (provisioning uses the same SSH path as the guest steps that did run).

---

## 8. Agent access and confinement (D5)

**Who can drive a VM (host side):** the control socket `<vm>/.vmac/control.sock` (0600) *is* the capability.
An agent that can see the VM folder (its working folder or anything below it) can use the socket. One that
can't, can't. This lines up with Claude Code's sandbox, which limits file access to the project tree.
- `vmac mcp` fixes its scope root to the folder it was launched in and only resolves VMs at or below it
  (`VMAC_SCOPE=strict`). There's no registry or name lookup and no `list` outside the root.
- The TCP API is off by default. If enabled, it binds 127.0.0.1 with a token stored in `credentials.json`
  inside the VM folder, so the token is also only readable by someone who can see the folder.
- An optional human-only `vmac serve` (Lume-style aggregate REST for all VMs) is off by default and never
  started by the skill.

**What an agent inside the guest can reach:** only the guest.
- No host folders unless you add `shares` (read-only by default, per share).
- Clipboard sync off by default.
- vmac-agent protocol is **host-initiated only**: the guest can't call any host action. The vsock listener is
  in the guest, and the host connects to it.
- Networking: `network: vmac` (the default since P10) keeps the guest off this Mac and the LAN, and
  `block internet` + allow rules confine it further; `network: none` has no network at all. NAT has the
  caveat in §7.
- The guest has no Apple ID and no host credentials. The only thing copied in is the per-VM SSH public key.

---

## 9. Window, Metal, fullscreen, user input
- `graphics: metal` attaches the paravirtualized Apple GPU (Metal works inside the guest), whether or not a
  window is shown. `graphics: none` means no screen at all (agent/SSH only).
- Modes: **headless** (activation policy accessory/prohibited), **window** (guest display follows the window
  when `autoResize`), **fullscreen takeover** (own Space, Dock and menu bar hidden, `capturesSystemKeys`,
  guest reconfigured to the screen's native pixels/PPI). **⌃⌥⌘F** exits; it's caught by a local event monitor
  before the guest sees it. The original resolution is restored on exit.
- Your real keyboard and mouse drive the guest when the window is focused. `input-mode`: `shared` (default),
  `api` (view-only for you while an agent works), `user` (API input returns 423). Toggle with ⌃⌥⌘I, the
  window menu, or the CLI.
- An agent-activity border, badge and ghost cursor show while API input arrives.
- Host shortcuts are all ⌃⌥⌘ (F fullscreen, I view-only, W hide, M minimize, Q stop) so every plain ⌘
  shortcut reaches the guest (P4 QA: ⌘Q/⌘W used to hit vmac's own menu). Takeover sets
  `.disableHideApplication` but **not** `.disableProcessSwitching`: that flag also kills the host's
  Exposé/Mission Control and Space swipes, which left users stuck in fullscreen (P5 QA). Host swipes can't
  be captured by any app, so they stay a way out; a 4 s "Press ⌃⌥⌘F to exit fullscreen" hint (host overlay,
  never in screenshots) shows on entry. Guest Mission Control: ⌃↑ — injected via the API it needs the fn
  flag (`ctrl+fn+up`), like the guest's symbolic hotkey definition.
- **Screen choice / external monitor** (user idea, P4 QA): `--screen external|main|N|name` on `start` and
  `view`, `window.screen` in vmac.json, `vmac view --list-screens`. Fullscreen on a second display gives the
  guest that whole monitor at native resolution; unplugging it brings the window back to the main screen.
- Window menu: View-only, Fullscreen, Capture system keys, Resize guest to window, Screenshot, Pause, Stop,
  Force stop.

---

## 10. Automation API (unix socket, HTTP/JSON)
| Method | Path | Notes |
|---|---|---|
| GET | `/v1/status` | state, IP, display, backends, input-mode, caps/overrides, storage health |
| PATCH | `/v1/config` | live-applicable fields (display, input-mode, clipboard, region re-apply) |
| GET | `/v1/screen?format&scale&maxWidth&cursor` | image; `X-Scale`, `X-Frame-Id` headers |
| GET | `/v1/screen/stream?fps` | MJPEG |
| GET | `/v1/screen/text?region` | Vision OCR |
| POST | `/v1/screen/wait` | `{text|stable|change, timeoutMs}` |
| POST | `/v1/input/pointer`, `/v1/input/key`, `/v1/input/type`, `/v1/input/batch` | `space: shot|px|norm`; `screenshotAfter` |
| POST | `/v1/exec` | via vmac-agent `{argv, root, gui, stdin, timeoutMs}` |
| POST | `/v1/files/push`, `/v1/files/pull`; GET/POST `/v1/clipboard` | via vmac-agent |
| POST | `/v1/power` | stop/forceStop/restart/pause/resume/suspend |
| POST | `/v1/window` | mode, inputMode |
| GET | `/v1/events` | SSE: state, frames, input-mode, StorageGuard, download progress |

**P5 findings (macOS 27.2 host and guest, verified live):**
- `VZGraphicsDisplay._takeScreenshotWithCompletionHandler:` is a *restricted* operation: without Apple's
  private `com.apple.private.virtualization` entitlement the VM service traps and the VM dies. Not used.
- Frames come from the IOSurface in a `VZVirtualMachineView`'s `_VZFramebufferView` layer: no Screen
  Recording permission, ~20 ms per screenshot. The view must be in an on-screen window, so headless VMs get
  an invisible 1×1 pt capture window (needs a GUI login session on the host).
- `_VZKeyboard` / `_VZScreenCoordinatePointingDevice` / `_VZScrollWheelEvent` work with the public
  entitlement. Pointer locations are normalized 0…1 from the top left; buttons are a mask (1/2/4). Events
  need ~80 ms gaps (settle, hold) or the guest merges them. A scroll delta of ~1.25 is one text line.
- The guest picks its own HiDPI framebuffer (2048×1280 for a 1920×1200@144 display), so pixel math uses the
  captured frame. The boot progress screen stays up ~20 s after Dock/Finder start; `wait desktop` detects it.
- Vision splits monospaced text into words ("line" "41"); rows are re-joined, and `find` falls back to
  near-miss matching (OCR reads "vmac" as "ymac"). Vision's `.fast` level is unusable on UI text.
- `_VZVNCServer` isn't needed (and would listen on TCP); the plan's VNC/SCK fallbacks are dropped.

Typing is layout-aware: a reverse keymap comes from `UCKeyTranslate` for the guest's configured layout.
Characters that can't be typed go through the clipboard plus ⌘V. Screenshots for LLMs default to 1280 px
wide, JPEG q80. Clicks in `shot` space map back through the last screenshot's scale.

---

## 11. Create flow
1. Preflight: entitlement, caps (§5), pool space for boot + data + IPSW (exact numbers on failure).
2. Create the folder, `credentials.json` (random password unless `--password`), SSH key.
3. Fetch the IPSW to the slowest pooled drive with room (resumable, cancellable, cached by build).
4. Hardware model, machine id, aux storage, sparse disks placed per §4. Run `VZMacOSInstaller`.
5. First boot with `VZMacGuestProvisioningOptions` (admin, random password, auto-login, SSH on). Network is
   NAT for setup even if the final mode is `none`.
6. Over SSH: install `vmac-agent` (LaunchDaemon + LaunchAgent), then switch to vsock.
7. Agent applies region, automation defaults, hostname, optional passwordless sudo, formats data volumes.
8. Shut down, apply the final network mode, take the `clean` snapshot, delete the IPSW (default).

`vmac create <name> --from <vm|snapshot>` clones with a new machine id, MAC and password. It takes seconds
and needs no download.

---

## 12. LLM integration
- **MCP tools:** `vm_status`, `vm_start`, `vm_stop`, `screenshot` (image block), `screen_text`, `find_text`,
  `wait_for`, `click`, `double_click`, `right_click`, `move`, `drag`, `scroll`, `type_text`,
  `press_keys`, `run_command`, `read_file`, `write_file`, `clipboard_get/set`, `open`, `set_display`.
  Input tools accept `screenshot_after`. Scope is strict (§8).
- **`vmac llm install`** (in the VM folder, or `--global`): `.claude/skills/vmac/SKILL.md` (the observe →
  act → verify loop, coordinate rules, prefer `run_command` over clicking, shortcut cheat-sheet, recovery
  steps, scope/safety rules), a `CLAUDE.md`/`AGENTS.md` pointer, and `.mcp.json`. `--global` installs the
  skill in `~/.claude/skills/vmac`, but scope still limits it to VMs below the agent's folder.
- **P6 findings:**
  - `vmac mcp` is in-process (no extra target): newline-delimited JSON-RPC, protocol 2025-06-18 (also
    accepts 2025-03-26 / 2024-11-05), tools only. Requests run concurrently; `notifications/cancelled`
    cancels the task. Tool failures are results with `isError` (message + hint), not JSON-RPC errors.
  - stdout is the protocol: the server dups it to a private fd and points fd 1 at stderr, so shared CLI
    code that prints (e.g. `HostLauncher.launch`) can't corrupt the stream.
  - 20 tools; `set_display` and `batch` left out for now (the CLI/socket have batch). `vm_start` never
    opens fullscreen on the user's screen (fullscreen config → window).
  - Typing: several clipboard pastes in one `type` raced on a busy guest (all came out as the last
    piece). Any text with untypeable characters is now pasted whole, once.
  - `Shell.run(timeout:)`: an ssh ControlMaster keeps the client's pipes open until the remote command
    ends, so after a timeout we stop waiting for them (2 s timeout now returns in ~2.5 s, not 5+).
  - Strict scope is applied after every lookup path (selector, `$VMAC_VM`, cwd, search below), so a cwd
    outside `VMAC_SCOPE_ROOT` can't open a way out.
  - Skill front matter: the description must be quoted (it contains ": ").

---

## 12a. Settings window (P8, after the API, MCP and performance work)

A native SwiftUI window in VMac.app, opened with `vmac ui`. It adds to the CLI, never replaces it: both
read and write the same `vmac.json` and share VMacCore's validation (Caps, Placer, config checks), so a
setting can't be valid in one and rejected in the other.

- **Sidebar:** VMs from the registry (and below the current folder), with state, a live screenshot thumbnail
  (from the P5 screen API), and Start / Stop / Open Window.
- **VM settings, in tabs:**
  - Hardware: CPU and memory sliders showing the soft cap and hard limit live; display presets including
    "match this screen".
  - Storage: drives with speed rank and free-space bar, data disks, snapshots with restore.
  - Region: searchable pickers fed by macOS's own locale, language, time zone and keyboard-layout lists.
  - Guest: automation defaults as toggles, appearance, opt-in passwordless sudo.
  - Advanced: overrides with their risk shown inline, network mode, shared folders.
  - Create-only fields greyed out; "applies on restart" badges on fields that need a reboot.
- **New VM:** a step-by-step `vmac create` that previews disk placement and caps before writing anything.
- Built with the macOS design guidance (macOS 27 window chrome, Liquid Glass where it fits).

### As built (P8)
- **Process:** `vmac ui` spawns a detached `vmac __ui` (log `~/.vmac/ui.log`, pid `~/.vmac/ui.pid`); a
  second `vmac ui` sends SIGUSR1 to bring it forward and select `--vm`. SwiftUI's App lifecycle opened no
  window at launch in this LSUIElement bundle (VM hosts stay out of the Dock), so the app is an AppKit shell
  (hand-built menu bar, NSWindow + NSHostingController with toolbar/title bridging) around SwiftUI views.
  The CLI's `View` and `List` commands were renamed `ViewCmd`/`ListCmd` (same command names) because they
  shadowed SwiftUI's types.
- **One set of rules:** `VMacCore/Settings.swift` holds `ConfigRules` (create-only keys, when a change
  applies: now / next start / guest setup / creation, validation incl. caps, save, notes) used by both
  `config set` and the window, and `CreateOptions` (New VM choices → `vmac create` arguments).
- **Commands run through the CLI:** start, stop/suspend, shutdown, force stop, view, pause/resume, `config
  apply`, snapshots, `disk move`, `perf bench` and `create` run this same binary as a child process, so the
  window can't drift from the CLI. New VM's review step runs `create --dry-run`; the real create is detached
  (survives the window) and logs to `~/.vmac/logs/create-<name>-<time>.log`, which the sidebar tails. A chosen
  password goes through `VMAC_CREATE_PASSWORD`, never argv.
- **Thumbnails:** `GET /v1/screen?preview=1` (640 px JPEG every 4 s for running VMs) doesn't change the
  "shot" scale agents' coordinates depend on.
- **Edits** stay in a per-VM draft until Save; vmac.json changed elsewhere reloads when there's no draft, or
  shows "changed on disk". Quitting with unsaved drafts asks first.
- **Tabs** (regrouped after P11, so each answers one question):
  - Overview: live thumbnail and state, macOS version, folder; "At a glance" rows (CPU & memory, display,
    storage, network, snapshots, performance) that open where each is set; IP, user, copy password / ssh.
  - General: name and folder; window input mode, system keys, screen; shared folders; clipboard (disabled:
    not implemented yet).
  - Hardware, with an icon bar for its subsections (a dot marks one with unsaved changes): CPU & Memory
    (sliders with cap, performance cores and hard limit; inline override with its risk), Display (presets
    incl. "match this screen", graphics), Storage (disks with real usage and drive, add/grow/remove, Move
    Disks To…, drive priority, sync and caching), Network (mode, MAC, what the VM may reach, forwards, log),
    Sound & Input (audio, keyboard, pointer).
  - macOS: what's set inside the guest, with Apply to VM at the top: Language & Region (searchable pickers,
    ordered language/keyboard lists), Formats, Appearance, Behavior (automation defaults, lean guest),
    Account (computer name; user read-only).
  - Snapshots: save the current system (name defaults to the date and time), saved snapshots newest first
    with when they were taken, Restore/Delete, the suspended session, Clone.
  - Performance (profile, stop action, opens as, screen capture, saved-session drive, warm snapshot, last
    cold start/resume/benchmark, host pressure and `perf` suggestions, Run Benchmark), Advanced (overrides
    with risks, vmac.json, host log). VMac ▸ Settings (⌘,) edits the storage pool and lists the drives.
- **Checking without clicks:** hidden `__ui` options `--tab <name>` (a tab or a Hardware subsection, e.g.
  `storage`), `--new-vm`, `--edit key=value` and
  `--snapshot <dir>` (renders the windows to PNG, then quits; works with the screen off).

---

## 12b. Performance and optimization settings

Goal: faster start (to a usable desktop / agent-ready guest) and a snappier running VM, especially on
this Mac (8 GB RAM, VM disk on a USB flash drive). Rule: **measure before and after every change**; keep
only what helps.

### Baseline (measured on `dev`, boot disk on the SanDisk USB flash drive, 4 CPU / 4 GB)
| What | Time |
|---|---|
| Cold start → SSH ready | 19 s (with `fsync` sync mode) |
| Cold start → desktop drawn (`start --timing`) | 37–59 s (the host was swapping ~6 GB at the time) |
| Screenshot / OCR / `exec` (shared SSH) | ~20 ms / ~0.3–0.5 s / ~0.2 s |
| Suspend / resume | 6 s / 12 s (1.3 GB state file) |
| Clean shutdown | 10–15 s |
| `vmac create` (cached installer) | 19 min |
| Drive: USB flash vs internal SSD | 2.7K vs 8.0K random-read IOPS; 100 vs 680 MB/s write |

### Measuring (first, so every lever can be judged)
- `vmac start --timing`: phase breakdown (config build, VZ start, guest boot, login, SSH/agent ready) logged
  to host.log and kept in `.vmac/timings.json` for comparison.
- `vmac perf`: current settings, last timings, host factors (memory pressure and swap, Low Power Mode,
  thermal state, drive speed rank) and concrete suggestions ("move boot disk to internal: ~3× faster I/O").
- `vmac perf bench`: repeatable run (cold start, resume, 20× exec latency, screenshot latency once P5 lands).

### Levers
| # | Lever | Helps | Expected effect (estimate, to verify) | Cost / risk |
|---|---|---|---|---|
| S1 | **Boot disk on the internal SSD**: `vmac disk move <drive>` (APFS copy + verify, snapshots move along); `perf` suggests it when space allows | start + run | biggest single win: ~3× random I/O | needs ~30–40 GB free internally |
| S2 | Sync mode by drive (`fsync` on external) | run | done; fewer full flushes | small loss window on power cut |
| S3 | Caching mode: compare `cached` vs `auto` on USB disks | start + run | host page cache serves repeat reads | uses host RAM; measure on 8 GB |
| S4 | Suspend state file on the fastest drive with room | resume | faster resume; spares the tight internal disk when it's slower | — |
| B1 | **Warm clean snapshot**: after setup, boot once more and wait until first-boot jobs settle (guest load average low for 60 s), then take `clean` | start after every `reset` | no first-boot housekeeping on each reset | +5–10 min once at create |
| B2 | **Stop = suspend** (`performance.stopAction: suspend`): `vmac stop` suspends, `vmac start` resumes with apps still open; `stop --shutdown` for a real shutdown | start | 12 s instead of cold boot, and no relaunching apps | state file ≈ guest RAM on disk |
| B3 | **Lean guest**: at setup, turn off non-essential background services that SIP allows (Siri and suggestions, Game Center, analytics submission, Apple Intelligence/model downloads where a setting exists, "reopen windows at login", Time Machine local snapshots) | start + run | less CPU/disk churn, especially in the first hours | each item verified on macOS 27; skip any SIP blocks |
| B4 | **Instant readiness**: vmac-agent tells the host "logged in and idle" over vsock, so `start --wait ready` returns immediately instead of polling SSH every 2 s | start | 1–2 s less, and a precise "ready" | needs vmac-agent (P5) |
| B5 | Pre-made templates: `create --from` clones a warm template in seconds (with P9) | create | minutes → seconds | disk space for one template |
| R1 | **Memory balloon `auto`**: on host memory pressure (or guest idle) shrink the guest's memory via the balloon device and give it back when needed | run (host and guest) | keeps the 8 GB Mac out of swap | must confirm macOS guests honour the balloon |
| R2 | CPU = performance cores by default (4 on M2); warn when spilling onto efficiency cores | run | steadier speed | already warned at create |
| R3 | **Agent display size**: smaller display for headless agent VMs (e.g. 1440×900) | run + P5 | fewer pixels to render, capture and encode | less screen space in the guest |
| R4 | Skip frame delivery when nobody is watching (no window, no screen API client) | run | less GPU/CPU while headless | hidden API (`setSuppressFrameUpdates`); keep a fallback |
| R5 | Audio off for headless agent VMs | run | small CPU saving | — |
| R6 | **Guest UI animations off** (window open/resize, Dock, Finder, Mission Control) | run | snappier UI, stable screenshots for agents | purely cosmetic |
| R7 | **Command latency**: reuse SSH connections (ControlMaster/ControlPersist) now; vmac-agent's persistent vsock channel later | run (agents) | `vmac exec` from ~0.3–0.5 s to tens of ms per call | — |
| R8 | Screenshot pipeline (P5): zero-copy IOSurface, GPU downscale, hardware JPEG, skip re-encoding unchanged frames | run (agents) | fast observe→act loops | part of P5 design |
| R9 | Host warnings: Low Power Mode, thermal throttling, heavy swap shown in `status`/`perf` | diagnosis | explains slowness | — |

Not possible with Virtualization.framework for macOS guests: NVMe disk controller (generic/Linux platform
only), ASIF or other non-RAW disk formats for VM disks, CPU pinning or core QoS for the VM.

### Settings shape (as built in P7)
```jsonc
"performance": {
  "profile": "balanced",       // agent | balanced | desktop | custom
  "stopAction": "shutdown",    // shutdown | suspend
  "leanGuest": true,
  "warmSnapshot": true,        // used by `create`
  "headlessFrames": "always",  // always | auto (release the capture view when no screen requests come)
  "stateDrive": "auto"         // where suspend writes the saved state
}
```
| Profile | For | Sets |
|---|---|---|
| `agent` | headless LLM-driven VMs | display 1440×900 @ 100 ppi (no auto-resize), audio off, stop = suspend, headless |
| `balanced` (default) | general use | display 1920×1200 @ 144, audio on, stop = shutdown, headless |
| `desktop` | you using it in a window | as balanced, but opens in a window |

All profiles keep lean guest on. A profile writes concrete values into vmac.json; editing one by hand makes it
`custom`. `max` (agent + host caching) was dropped: `cached` measured slower (S3). `balloon` and `sshReuse`
were dropped too (R1 hangs the guest; SSH reuse is always on). The settings window (P8) gets a Performance
tab showing the same values and the last measured timings.

### P7 results (measured on `dev`, boot disk on the USB flash drive, 8 GB host swapping 5–7 GB throughout)
| # | Lever | Result | Decision |
|---|---|---|---|
| — | `vmac perf`, `perf bench`, `perf profiles` | bench: idle CPU/load 80 s after boot, exec/screenshot/OCR latency, suspend, resume, shutdown, cold start; history in .vmac/bench.json | ✅ |
| B2 | stop = suspend | `vmac stop` 10 s, `vmac start` resumes in 11–14 s to desktop (vs 28–56 s cold) with apps open; state file 1.4 GB for 4 GB RAM | ✅ agent profile |
| — | resume while the Mac is locked | VZ fails the restore with "permission denied" (VZErrorDomain 12) while the screen is locked; saving still works. Old code then deleted the state and cold-booted. Now `start` refuses and keeps the session (`--discard-state` overrides) | ✅ (to confirm unlocked) |
| S4 | state file placement | fastest drive the VM uses with room for its memory, or `stateDrive`; pointer in .vmac/state.location | ✅ |
| B3 | lean guest | 14 preference switches apply (Siri, suggestions, Game Center, analytics, Time Machine, window restore, crash dialogs, handoff, update checks). `launchctl disable` of Apple's agents (Siri, media/photo analysis, suggestd, intelligence*, duetexpertd) is reset by launchd with SIP on, even within the same boot, so the big post-boot CPU users can't be turned off. Post-boot load unchanged within noise | ✅ kept (harmless), no measurable gain |
| S1 | `disk move` | sparse copy (SEEK_DATA/HOLE, zero chunks skipped, F_NOCACHE), verify, snapshots rebuilt as clone + changed chunks (stay shared). Tested both ways with a throwaway VM; dev's 32 GB boot disk doesn't fit the internal SSD's 7 GB usable, so `perf` explains that instead | ✅ |
| S3 | caching `cached` vs `auto` (USB) | cold start to desktop 46–48 s cached vs 28–36 s auto (host page cache competes with an 8 GB host) | ❌ keep auto |
| R1 | balloon | shrinking the target (4 → 2 GB, and 4 → 3 GB) hangs a macOS 27.2 guest for good, even after restoring the target | ❌ removed; device stays configured (unused) so saved states remain valid |
| R3 | agent display | at 144 ppi the guest picks 2048×1280 px = 1024×640 pt regardless of the configured size; at 100 ppi it renders 1440×900 at 1×: screenshot 20 → 14 ms, OCR 138 → 106 ms, more room | ✅ agent: 1440×900 @ 100 |
| R4 | release frames when idle | ~0.2% host CPU saved, +140 ms on the next screenshot | ❌ default `always`, `auto` opt-in |
| R5 | audio off for agents | in agent profile (not separately measurable) | ✅ |
| R9 | host warnings | memory pressure, swap, Low Power Mode, thermal in `perf` and `perf bench` | ✅ |
| B1 | warm clean snapshot | fresh `create --profile agent` (31 min total): the warm-up boot (what every reset replayed before) reached the desktop in 61 s and needed 875 s for load < 2; booting from the warm `clean` reached it in 32 s and was quiet after ~290 s | ✅ default on (`create --no-warm-snapshot` skips) |
| B4 | instant readiness via vmac-agent | needs vmac-agent (not built yet) | later |

Other findings: guest post-boot load falls from ~7 to <1 within ~4 min of a cold boot on this guest (it was
~40 at 80 s in the first runs of the night, before the guest had finished one-off jobs). Host memory pressure
moves every number by tens of percent; `perf bench` records host state with each run for that reason.

### Order of work
1. Quick wins alongside P5 (they make the agent loop faster): `start --timing` ✅, R7 SSH reuse ✅, R6
   animations off ✅ (`vmac config apply` re-applies it to existing VMs). Moved to P7: `vmac perf` and B1
   warm snapshot (needs a fresh `create` to verify).
2. Milestone **P7 Performance** ✅: profiles and the `performance` block, B2 stop = suspend, B3 lean guest,
   S1 `disk move`, S3/S4, R1 balloon (rejected), R3–R5, R9, B1 warm snapshot. B4 waits for vmac-agent.

---

## 13. Source layout
```
Package.swift
Sources/vmac/           CLI (ArgumentParser)
Sources/VMacCore/       config, caps, storage pool + ranking, registry, discovery, IPSW, installer,
                        VZ config builder, snapshots/clone, credentials
Sources/VMacHost/       host process: VMController, window/fullscreen/input arbitration, ControlServer,
                        FrameSource/InputSink, OCR, keymap, StorageGuard, AgentLink
Sources/VMacPrivate/    ObjC declarations of hidden VZ classes + runtime checks
Sources/VMacAPI/        shared types, unix-socket HTTP client, agent wire protocol
Sources/VMacMCP/        MCP stdio server
Sources/vmac-agent/     guest agent (LaunchDaemon/LaunchAgent)
Sources/VMacNet/        [later] userspace router
Resources/              Info.plist, entitlements, templates (SKILL.md, AGENTS.md), launchd plists
scripts/build.sh  scripts/install.sh
Tests/VMacCoreTests  Tests/VMacHostTests  Tests/VMacIntegrationTests (VMAC_IT=1)
```

---

## 14. Milestones
| # | Milestone | Done when |
|---|---|---|
| P0 | Spikes: hidden input on a 27.2 guest; frame backend choice; `_VZVNCServer` bind address; provisioning skips Setup Assistant; window from a detached process; vsock agent round trip | findings recorded, backend order final |
| P1 | Package, build/sign/install, config, caps + overrides, storage pool/ranking, discovery/scope, `doctor`, `ipsw` | `vmac doctor` and `vmac storage list` correct (no VM needed) |
| P2 | `create` end to end (provisioning, agent install, region, clean snapshot) | blank → logged-in admin desktop, `vmac exec -- sw_vers` works |
| P3 | Host process + lifecycle + StorageGuard | VM survives terminal close; guard pauses on low space |
| P4 | Window, fullscreen takeover, input modes, activity indicator | manual QA checklist |
| P5 ✅ | Screen/input API, OCR, typing, exec/files/clipboard | TextEdit driven live through the CLI (typing, chords, drag-select, copy, scroll) |
| P6 ✅ | MCP, skill, `llm install`, strict scope | Claude Code completes a task in the VM using only the skill (Sonnet, Bash blocked: Calculator 1234×5678 → 7,006,652 in 28 s) |
| P7 ✅ | Performance (§12b): profiles, stop = suspend, lean guest, `disk move`, balloon, `perf` | every lever measured (§12b P7 results); resume 11–14 s vs 28–56 s cold start; balloon and host caching rejected on measurement |
| P8 | Settings window (`vmac ui`, §12a), including a Performance tab | every vmac.json setting editable with live caps; New VM flow matches `vmac create` (built; QA pending) |
| P9 ✅ | Data disks across drives, `disk grow`, clone/`--from`, shares (snapshots/`reset` already done) | clone boots renamed; boot disk grown 64→80G with recovery intact; data disk formatted, grown, reformatted after restoring an older snapshot; shares change live |
| P10 ✅ | `network: vmac` router + policies + forwards; then default | guest can't reach host/LAN; allow-list works (host address and alias refused, `block internet` + `allow example.com` only reaches example.com; default for new VMs) |
| P11 ✅ | Docs, `--json` everywhere, polish | every command takes `--json` (errors as `{"error": …}` with exit codes; confirmations need `--yes`); generated reference in docs/CLI.md; `vmac completion` |

P1 and the non-VM parts of P3–P6 can be built and unit-tested now. Anything that boots a VM waits for disk
space.

---

## 15. Risks
| Risk | Mitigation |
|---|---|
| Hidden VZ symbols change in a macOS update | isolated module, runtime checks, public fallbacks, `doctor` |
| `_VZVNCServer` listens on all interfaces | prefer the IOSurface path; verify loopback or fall back to SCK |
| Provisioning leaves first-run screens | agent dismisses known prompts; `create` verifies with OCR |
| 8 GB host | 6 GB soft cap, memory-balloon device, one VM at a time |
| Host disk fills under sparse images | reserve + StorageGuard auto-pause |
| External drive unplugged while running | StorageGuard pauses the VM on unmount notice (DiskArbitration) and resumes on remount; crash-safe disk sync mode `full` for data disks |
| NAT reaches host/LAN | documented; `network: none`; router milestone P10 |
| Userspace TCP stack complexity | scoped as its own milestone; NAT stays available |
