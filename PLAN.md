# vmac: implementation plan (rev 2)

A Swift CLI (`vmac`) that creates and runs macOS virtual machines using Apple's Virtualization.framework (VZ).
It offers an optional native window, a fullscreen "takeover" mode, resource caps with overrides, multi-drive
storage, and a local automation API plus an MCP server so LLM agents can see and drive the VM.

Status (2026-11-30): **P1, P2 and P3 done** (control socket, live status, pause/resume/suspend/restart,
view/hide, StorageGuard); P4 window work partly done (window, fullscreen takeover, show/hide). See README
"Status". ✅ = verified on this machine.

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
- Networking: full confinement with `network: none` now, or `network: vmac` once the router ships. NAT has
  the caveat in §7.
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

---

## 12a. Settings window (P7, after the API and MCP)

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
| P5 | Screen/input API, OCR, typing, exec/files/clipboard | integration test drives TextEdit |
| P6 | MCP, skill, `llm install`, strict scope | Claude Code completes a task in the VM using only the skill |
| P7 | Settings window (`vmac ui`, §12a) | every vmac.json setting editable with live caps; New VM flow matches `vmac create` |
| P8 | Data disks across drives, `disk grow`, clone/`--from`, shares (snapshots/`reset` already done) | — |
| P9 | `network: vmac` router + policies + forwards; then default | guest can't reach host/LAN; allow-list works |
| P10 | Docs, `--json` everywhere, polish | — |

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
| NAT reaches host/LAN | documented; `network: none`; router milestone P8 |
| Userspace TCP stack complexity | scoped as its own milestone; NAT stays available |
