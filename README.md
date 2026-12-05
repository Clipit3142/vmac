# vmac

Create and run macOS virtual machines from the terminal with Apple's Virtualization.framework.
A VM is a folder; a fresh VM is a clean macOS install with a single `admin` user.

Design and roadmap: [PLAN.md](PLAN.md). Every command and option: [docs/CLI.md](docs/CLI.md).

## Build and install

```bash
scripts/build.sh            # debug build → dist/VMac.app (ad-hoc signed with the virtualization entitlement)
scripts/install.sh          # release build → ~/Applications/VMac.app + ~/.local/bin/vmac
scripts/test.sh             # unit tests (builds outside ~/Desktop; see the script for why)
```

## Use

```bash
vmac ui                             # settings window: your VMs, live state, every setting, New VM
vmac doctor                         # check this Mac, the build, storage, installer cache
vmac storage list                   # drives, speed rank, usable space
vmac storage bench ed256gb          # measure a drive's real speed (refines the rank)

vmac create dev --in ~/VMs          # new VM folder ~/VMs/dev (≈20–40 min first time)
vmac create dev --dry-run           # show placement and resources without creating
vmac start --vm ~/VMs/dev --window  # boot it in a window (⌃⌥⌘F toggles fullscreen takeover)
vmac status                         # from inside ~/VMs/dev, or any folder above it
vmac start --wait desktop           # return once the desktop is up (--timing also prints each phase)
vmac exec -- sw_vers                # run a command in the guest
vmac exec --gui -- open -a TextEdit # run inside the logged-in desktop session (needed for GUI apps)
vmac ssh                            # interactive shell
vmac cp notes.txt vm:Desktop/       # copy a file in (or out: vmac cp vm:/tmp/log.txt .)
vmac clipboard get / set "text"     # guest clipboard
vmac stop                           # graceful shutdown, or suspend if performance.stopAction=suspend (--shutdown, --force)
vmac restart                        # clean shutdown + start, same window mode
vmac pause / vmac resume            # freeze the CPU in memory / continue
vmac suspend                        # save full state to disk and quit; `vmac start` continues where it left off
vmac view [--fullscreen] / vmac hide  # show or close the window of a running VM (it keeps running)
vmac input-mode api                 # view-only for you (agent has control); `user` locks agents out; `shared` = both
vmac start --view-only --window     # start watching without being able to bump anything (⌃⌥⌘I toggles)
vmac logs -f                        # follow the host process log
vmac reset                          # wipe back to the freshly created state
vmac snapshot create before-test    # instant APFS snapshot (VM stopped)
vmac config set memory=6G cpu=4     # applies on next start; caps checked
vmac config keys network            # every setting: its value, what it accepts, when it applies
vmac net allow github.com           # network rules (new VMs reach the internet, not this Mac or the LAN)
vmac config apply                   # re-apply region and guest defaults to the running VM
vmac delete                         # remove disks, snapshots, password
```

Every command takes `--json` for scripts: errors come back as `{"error": {"code", "message", "hint"}}` with a
non-zero exit code, and commands that ask first (`delete`, `reset`, …) need `--yes` with it. Shell completion:
`vmac completion zsh|bash|fish` (install steps in `vmac completion --help`). Details in
[docs/CLI.md](docs/CLI.md#conventions).

### Disks, clones and shared folders

```bash
vmac clone dev bot                  # a new VM in seconds: APFS clones of dev's disks (dev must be off)
vmac clone dev bot --snapshot clean # from a snapshot: works while dev runs or is suspended
vmac create big --from dev:clean --cpu 6 --disk 120G   # a clone with create options on top
vmac disk add 100G                  # data disk: the guest formats it at its next start, as ~/Storage
vmac disk grow boot 96G             # or +32G; the guest grows its volume at the next start
vmac disk remove data-1             # deletes the image and its snapshots
vmac share add ~/src --rw           # the guest sees /Volumes/My Shared Files/src (read-only without --rw)
vmac share set src --read-only      # or --rw, --rename NEW
vmac share list / vmac share remove src
vmac start --without-data           # boot with only the boot disk (a data disk's drive is unplugged)
vmac disk drives --all              # the drives this VM's new disks go on, in priority order, plus the rest
vmac disk drives set ed256gb internal   # use these drives, in this order
vmac disk drives sort free          # or speed, capacity, name; then `move T7 --to 1` to adjust
vmac create big --drives T7,internal --disk 300G   # boot disk on T7 if it fits, overflow on the internal SSD
```

- **Drive priority**: each VM has its own ranked list of drives (any mounted APFS drive, not only pooled
  ones). New disks go on the first drive with room; when it's full, the next one is used. That covers the
  boot disk and overflow at create, and `disk add`. Existing disks stay put (`disk move` moves them). With
  no list a VM uses the storage pool, fastest first. In `vmac ui` (Hardware › Storage, and the Hardware step when
  creating a VM) drag drives to rank them, or use the arrows and the Speed / Free space / Capacity / Name buttons.

- **Clones** get their own machine ID, MAC address, API token and host name (applied at the first start),
  keep the source's account and password, and get a `clean` snapshot of their own. Disks on the same drive
  share space with the source until either VM writes; `--drive` copies them to another drive instead.
- **Disk changes** need the VM off (not suspended: a saved session expects the same disks). Work the guest
  has to do afterwards (format, grow, rename) runs over SSH at the next start, or right away with `vmac
  config apply` on a running VM; `vmac disk list` shows what's pending.
- **Growing the boot disk**: macOS keeps its recovery partition at the end of the disk, so vmac moves it
  to the new end first (bytes, type and name intact), rewrites both partition tables, and verifies the
  result. A copy-on-write backup of the image is kept until it's done and put back if anything fails, even
  after a crash. Disks can't shrink. Snapshots keep the old size: restoring one shrinks the disk back.
- **Data disks and snapshots**: the guest encrypts data volumes with a key tied to the system that
  formatted them. Restoring a snapshot taken before a data disk was added leaves a system that can't unlock
  it, so `snapshot restore` and `reset` empty such disks and the guest formats them again (the confirmation
  says so). Cloning a snapshot leaves such disks out.
- **Shared folders** change on a running VM at once if it started with at least one; otherwise at its next
  start. They're opt-in and read-only unless you add `--rw`.

### Network

New VMs use vmac's own router (`network: vmac`): the guest reaches the internet, but not this Mac or
your LAN, until you say so. No root, no entitlement; the traffic is vmac's own, so a host firewall such as
Little Snitch sees it.

```bash
vmac net                            # mode, rules, forwards, counters
vmac net allow github.com           # a name covers its subdomains
vmac net block internet             # allow-list mode: only what you allow gets through
vmac net allow 192.168.1.20         # one LAN address (`allow lan` for all of it)
vmac net allow host                 # this Mac, as host.vmac.internal (its 127.0.0.1 services)
vmac net forward 8080:80            # this Mac's 127.0.0.1:8080 reaches the guest's port 80 (0.0.0.0:8080:80 for the LAN)
vmac net log -f                     # connections, blocks and lookups as they happen (--blocked for blocks only)
vmac net test example.com           # would the guest get there, and which rule decides
vmac create bot --block internet --allow pypi.org --forward 2222:22   # rules from the start
```

- **What's blocked by default**: this Mac's own addresses, private and link-local ranges (10/8,
  172.16/12, 192.168/16, 100.64/10, 169.254/16), loopback and multicast. Everything else is allowed.
- **Precedence**: the longest matching address prefix wins (`allow 192.168.1.20` beats the built-in
  `192.168.0.0/16` block); a rule for exactly a built-in range replaces it. Name rules match the names the
  guest looked up through vmac's DNS for that address; the most specific name wins and a block wins ties.
  A name rule beats an address rule, so `block internet` + `allow github.com` works, but a name never opens
  this Mac or the LAN (allow those by address, `host` or `lan`), so a DNS answer can't be used to reach them.
- **Changes apply at once** to a running VM, and open connections the new rules block are reset. The
  rules live in vmac.json (`network.allow`, `block`, `forward`, `log`) and in the settings window.
- **Inside the guest** it looks like an ordinary network: address 10.233.233.2, gateway and DNS
  10.233.233.1, IPv4 only (lookups for IPv6 addresses come back empty, so apps use IPv4 at once). TCP, UDP
  and ping work; vmac's SSH-based features (`exec`, `cp`, setup steps) reach the guest through a private
  socket in `.vmac/`, not over the network.
- **Limits**: name rules only see lookups that go through vmac's DNS; with the internet allowed, a guest
  can use its own DNS-over-HTTPS and connect by address. Use `block internet` when that matters. Shared
  CDN addresses can serve both an allowed and a blocked name, and then the block wins.
- `network: nat` (Apple's NAT) is still there: the guest can then reach this Mac's network services and
  the LAN. Existing VMs keep the mode they were created with; switch with
  `vmac config set network.mode=vmac` (at the next start). `network: none` has no network device at all.

### Settings window

`vmac ui` opens a native window (it detaches, so the terminal returns; running it again brings the window
forward, `--vm dev` selects a VM). The sidebar lists registered VMs and those below the folder you ran it in,
with their state and a live thumbnail of running ones. Each VM has these tabs:

- **Overview**: the live view, state and a row per area (CPU & memory, display, storage, network,
  snapshots, performance) that opens where it's set, plus the IP, user, password and SSH command.
- **General**: name, window behaviour, shared folders and clipboard.
- **Hardware**: CPU & Memory, Display, Storage, Network, and Sound & Input, picked from the icons at the top.
- **macOS**: what's set inside the guest: language and region, formats, appearance, behaviour, account.
- **Snapshots**: save the current system, go back to a saved one, or clone it into a new VM.
- **Performance** and **Advanced**: profile, stop action and benchmarks; cap overrides and vmac.json.

How the window works:

- Edits stay in the window until you press Save (⌘S). They're checked with the same rules as `vmac config
  set`: caps are shown under the CPU, memory and display controls, going over one asks for its override
  inline, and fixed-at-creation fields are read-only.
- Badges say when a change takes effect: "applies on restart" for a running or suspended VM, "apply to
  guest" for region and guest settings (Apply to VM runs `vmac config apply`).
- Start, stop, show window, snapshots, disk moves and the benchmark run the same `vmac` commands you'd type.
  Their output shows in the bar at the bottom.
- Hardware › Storage adds, grows and removes data disks (⋯ next to each disk) and shows guest steps waiting
  for the next start. Clone (⌘D, or Clone… in Snapshots) copies the VM or one of its snapshots. Saving
  a change to shared folders applies it to a running VM when possible.
- New VM (⌘N) walks through name, profile, hardware, region and account. The review step runs `vmac create
  --dry-run` with those choices, so it shows exactly the placement and caps the real run will use. Creation
  then runs in the background (log in `~/.vmac/logs/`) and survives closing the window.
- VMac ▸ Settings (⌘,) picks which drives new VMs may use (the storage pool).

### Performance

```bash
vmac perf                           # settings, last start/resume times, host memory/power, suggestions
vmac perf bench                     # ~4 min: idle load, exec/screenshot/OCR latency, suspend/resume, cold start
vmac perf profiles                  # agent | balanced (default) | desktop, and what each sets
vmac create bot --profile agent     # or later: vmac config set performance.profile=agent
vmac disk list                      # each disk: size, space used, drive
vmac disk move internal             # move the boot disk (and its snapshots) to a faster drive
```

- A profile writes concrete values into `vmac.json` (display, audio, window, stop action); editing one of
  them by hand makes the profile `custom`. `agent`: no audio, `vmac stop` suspends, headless.
- `performance.stopAction: suspend`: `vmac stop` (and closing the window, and MCP `vm_stop`) saves the
  session; `vmac start` resumes it with apps still open (about 11–14 s instead of a 30–55 s cold start on a
  USB drive). `vmac stop --shutdown` always shuts down. The saved state goes on the fastest drive the VM
  already uses that has room for its memory (`performance.stateDrive` picks one).
- macOS only resumes a saved session while you're logged in and the Mac is **unlocked**; while it's locked
  `vmac start` refuses and keeps the session (`--discard-state` boots fresh instead).
- `performance.leanGuest` (on in every profile) turns off Siri, suggestions, Game Center, analytics, Time
  Machine, window restoring and crash dialogs in the guest; `vmac config apply` applies it to an existing VM.
- `vmac create` boots the new VM once more and waits for first-boot jobs to settle before taking the `clean`
  snapshot, so every `vmac reset` starts settled (`--no-warm-snapshot` skips it).
- On an 8 GB Mac, host memory pressure dominates everything: `vmac perf` shows it; quit other apps.

### Screen and input (for scripts and LLM agents)

```bash
vmac screen shot -o now.jpg         # 1280 px wide JPEG by default (--full, --format png, --region x,y,w,h)
vmac screen text                    # on-device OCR of everything on screen (--boxes adds positions)
vmac screen find "Continue"         # prints "x y" of the text (exit 2 if absent)
vmac input click $(vmac screen find "Continue")
vmac input type "Hello, world"      # layout-aware; emoji and other scripts go via the clipboard
vmac input key cmd+s                # chords in order: vmac input key cmd+a delete
vmac input scroll 640 400 --dy 10   # lines; positive = further down
vmac input drag 100 200 400 200     # also: move, down, up, click --double/--right/--mods cmd
vmac screen wait --text "Saved"     # or --gone T, --stable 1s, --change, --desktop; --timeout 30s
vmac input batch steps.json         # many steps in one call (see `vmac input batch --help`)
```

Coordinates are "shot" pixels by default: the pixels of the screenshots vmac hands out (the most
recent screenshot sets the scale; before any, it's the default 1280-px width). `--space px` uses the guest's
framebuffer pixels, `--space norm` 0…1. Input commands take `--screenshot FILE` to save what the screen
looks like right after. Input is asynchronous in the guest: check the result (`screen wait`) rather than
assuming it landed. When the user locks agents out (`vmac input-mode user`) input is refused with exit
status 8; screenshots still work. Screenshots need the VM to have been started from a GUI login session
(not over SSH); vmac keeps an invisible 1×1 capture window for headless VMs.

Resources are capped to what this Mac can give (CPU: cores − 1, memory: RAM − 2G, disk: drive free space
minus a reserve, display: your largest screen). `--override memory` (or cpu, disk, display) lifts a soft cap
with a warning. Apple's hard limits (host RAM, 1 display, 2 running macOS VMs) can't be lifted.

While a VM runs, StorageGuard checks its drives every 10 seconds: below 2G free (or if a drive is
unplugged) the VM is paused so its disk can't be corrupted, and it resumes by itself once there's 4G free.

### LLM agents (MCP and skill)

```sh
cd ~/VMs               # the folder you open Claude Code in: the VM folder or a project above it
vmac llm install       # .claude/skills/vmac/SKILL.md + .mcp.json (+ a pointer in existing CLAUDE.md/AGENTS.md)
```

Claude Code then asks once to approve the `vmac` server and can see and drive the VM: `vm_list`,
`vm_status`, `vm_start`, `vm_stop`, `screenshot` (image), `screen_text`, `find_text`, `wait_for`, `click`,
`move`, `drag`, `scroll`, `type_text`, `press_keys`, `run_command`, `read_file`, `write_file`, `open`,
`clipboard_get`, `clipboard_set`. Coordinates are pixels of the screenshots the tools return.

- Scope is strict: `vmac mcp` only reaches VMs at or below the folder it starts in, never registry names.
- Other MCP clients: command `vmac`, args `["mcp"]`, working directory = the project.
- `vmac llm prompt` prints the agent guide for agents without skills; `--global` installs the skill in
  `~/.claude/skills`; `vmac llm uninstall` removes what install wrote (`--skill`, `--mcp`, `--claude-md`,
  `--agents-md` pick parts for both).

## Control socket

Each running VM serves HTTP/JSON on `<vm>/.vmac/control.sock` (owner-only; reaching the file is the
permission). The CLI uses it; so can scripts:

```bash
curl -s --unix-socket ~/VMs/dev/.vmac/control.sock http://vmac/v1/status
curl -s --unix-socket ~/VMs/dev/.vmac/control.sock http://vmac/v1/power -d '{"action":"pause"}'
curl -s --unix-socket ~/VMs/dev/.vmac/control.sock http://vmac/v1/window -d '{"mode":"window"}'
```

```bash
S=~/VMs/dev/.vmac/control.sock
curl -s --unix-socket $S "http://vmac/v1/screen?maxWidth=1280&format=jpeg" -o shot.jpg   # X-Vmac-* headers describe it
curl -s --unix-socket $S "http://vmac/v1/screen/find?text=Continue"
curl -s --unix-socket $S http://vmac/v1/input/pointer -d '{"action":"click","x":640,"y":400,"screenshotAfter":true}'
```

| Endpoint | Body / query |
|---|---|
| `GET /v1/status` | |
| `POST /v1/power` | `{"action": stop|forceStop|pause|resume|suspend}` |
| `POST /v1/window` | `{"mode": headless|window|fullscreen}` |
| `POST /v1/input-mode` | `{"mode": shared|api|user}` |
| `GET /v1/screen` | `format=png|jpeg`, `maxWidth` (0 = full), `quality`, `region=x,y,w,h`, `space` |
| `GET /v1/screen/size` | |
| `GET /v1/screen/text`, `GET /v1/screen/find` | `text` (find), `region`, `space` |
| `POST /v1/screen/wait` | one of `text`, `gone`, `stableMs`, `change`, `desktop`; `timeoutMs`, `screenshotAfter` |
| `POST /v1/input/pointer` | `action` move|click|down|up|drag, `x`, `y`, `toX`/`toY`, `button`, `count`, `modifiers`, `space` |
| `POST /v1/input/scroll` | `x`, `y` (optional), `dx`, `dy` (lines), `space` |
| `POST /v1/input/key` | `{"keys": ["cmd+space", "return"]}` |
| `POST /v1/input/type` | `{"text": "…", "delayMs": 15}` |
| `POST /v1/input/batch` | `{"steps": [{"pointer": {…}}, {"type": {…}}, {"key": {…}}, {"wait": {…}}, {"sleepMs": 500}]}` |

Input endpoints accept `"screenshotAfter": true` and then return the screenshot base64-encoded. Errors are
JSON with an HTTP status: 400 bad request, 409 wrong state, 423 agents locked out, 504 timeout.

## Window

| Key / menu | Effect |
|---|---|
| ⌃⌥⌘F | fullscreen takeover on/off (Dock and menu bar hidden, ⌘Tab etc. go to the VM) |
| ⌃⌥⌘I | view-only on/off: your keyboard and mouse stop reaching the VM so you can watch an agent |
| ⌃⌥⌘W | close the window, VM keeps running (`vmac view` brings it back) |
| ⌃⌥⌘M | minimize |
| ⌃⌥⌘Q / close button | shut the VM down cleanly |
| Input menu | Shared · View Only · Lock Agents Out |
| View menu | Match Guest to Window Size · Restore Configured Resolution |

All plain ⌘ shortcuts (⌘Q, ⌘W, ⌘Tab, ⌘Space, …) go to the guest; the host's own keys are all ⌃⌥⌘.
macOS's three- and four-finger swipes (Spaces, Mission Control) are handled by the host before any app
sees them, so they can't reach the VM. They stay the host's, in fullscreen too: swiping is a way back to
your Mac, and fullscreen shows a "Press ⌃⌥⌘F to exit fullscreen" hint when it starts. For the guest's
Mission Control use the keyboard (⌃↑, or `vmac input key ctrl+fn+up` from the API). Pinch, rotate, smart
zoom and scrolling do reach the guest.

**External monitor as the VM's screen.** `vmac view --fullscreen --screen external` (or `vmac start
--fullscreen --screen external`) gives the VM the whole second display at its native resolution, so it
behaves like a separate computer next to your Mac. `vmac view --list-screens` shows the choices (a number or
part of the monitor's name also works); `vmac config set window.screen=external` makes it the default. Needs
"Displays have separate Spaces" (System Settings › Desktop & Dock) or the other screen goes blank. If the
monitor is unplugged, the window comes back to the main screen.

While an agent sends input, the window shows an orange border, an "agent" badge and a ghost cursor
where it last clicked.

## Status

Working: `doctor`, `storage`, `ipsw`, `create` (install + automatic admin account + region/settings + clean
snapshot), `start` (background or `--foreground`, headless/window/fullscreen, resumes suspended VMs),
`stop`, `restart`, `pause`, `resume`, `suspend`, `view`, `hide`, `status` (live), `list`, `info`, `logs`,
`config` (incl. `apply`), `exec` (incl. `--gui`), `ssh`, `cp`, `clipboard`, `snapshot`, `reset`, `delete`,
the control socket, StorageGuard, input modes (`input-mode`, `start --view-only`, ⌃⌥⌘I), the agent
indicator, the screen/input API (`screen`, `input`, `start --wait/--timing`; P5), and the MCP server and
skill (`mcp`, `llm install|uninstall|prompt`; P6), and performance (`perf`, `perf bench`, profiles,
stop = suspend, lean guest, warm clean snapshot, `disk list|move`; P7), the settings window (`ui`; P8),
disks, clones and shared folders (`disk add|grow|remove`, `clone`, `create --from`, `share`,
`start --without-data`; P9), the vmac network router (`network: vmac`, `net`; P10, the default for
new VMs), and `--json` on every command, `completion` and the generated reference (P11).

Not yet: guest agent over vsock, keyboard layouts other than U.S. See PLAN.md milestones.
