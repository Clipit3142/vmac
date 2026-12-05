# vmac command reference

Generated from the CLI's own help by `scripts/cli-reference.py`; don't edit by hand.
`vmac help <command>` and `vmac <command> --help` show the same text in the terminal.

## Conventions

### Which VM a command acts on

Commands that act on a VM take `--vm <path|name>`. Without it vmac uses `$VMAC_VM`, then the current
folder if it is a VM folder, then the single VM folder below it. A name is looked up below the current
folder, then in the list of VMs vmac knows (`vmac list`). Something spelled like a path (`./dev`,
`~/VMs/dev`, `/Volumes/x/dev`) is only ever a path. The search below the current folder gives up after a
few seconds (a cloud-synced folder can be slow to open); pass `--vm` then.

Under an agent (`VMAC_SCOPE=strict`, set by `vmac mcp` and the skill) only VMs at or below the agent's
folder can be reached, and the list of known VMs isn't consulted.

### JSON output

Every command that prints something takes `--json`:

- **Reads** (`status`, `info`, `list`, `config show`, `net show`, `storage list`, …) print one JSON value.
- **Changes** print an object with `message` and, when there is something to add, `warnings`, `notes` and
  `details`. A few commands print a richer object instead (`config set`, `net allow`, `share add`, `llm install`).
- **Logs** (`logs`, `net log`) print an array of lines; with `--follow` they print one JSON object per line
  (JSON Lines) as they arrive.
- **Errors** print this to stdout and exit with the code below:

  ```json
  {"error": {"code": "notFound", "message": "no VM named or located at 'x'", "hint": ""}}
  ```

  `hint` is an empty string when there is none.
- **Confirmations**: commands that ask first (`delete`, `reset`, `snapshot restore`, `disk remove`,
  `ipsw prune`) can't ask in JSON mode. Pass `--yes` with `--json`, or they fail with a usage error.

Mistyped options and arguments are reported by the argument parser as text on stderr with exit code 64,
even with `--json`.

### Exit codes

| Code | `error.code` | Meaning |
|---|---|---|
| 0 | | Success |
| 1 | `usage` | Bad value, missing confirmation, or an ambiguous VM |
| 2 | `notFound` | No such VM, snapshot, disk, drive, or setting |
| 3 | `wrongState` | The VM isn't in a state that allows this (e.g. running when it must be stopped) |
| 4 | `guestUnreachable` | The guest doesn't answer over SSH |
| 5 | `timeout` | Waited too long (start `--wait`, a folder search, a guest command) |
| 6 | `capExceeded` | Over a resource cap (CPU, memory, disk, host RAM) |
| 7 | `storage` | Not enough space, or the drive holding the VM's disks is missing |
| 8 | `locked` | Input mode is `user`: agents are locked out |
| 10 | `virtualization` | Virtualization.framework refused or failed |
| 11 | `io` | File or socket error |
| 64 | | Mistyped command line (from the argument parser) |

`vmac exec` exits with the guest command's own exit code.

### Shell completion

```bash
mkdir -p ~/.zfunc && vmac completion zsh > ~/.zfunc/_vmac   # zsh; then in ~/.zshrc, before compinit: fpath=(~/.zfunc $fpath)
vmac completion bash > ~/.vmac-completion.bash && echo 'source ~/.vmac-completion.bash' >> ~/.bashrc
vmac completion fish > ~/.config/fish/completions/vmac.fish
```

## Commands

- [`vmac create`](#vmac-create): Create a new VM folder and install a clean macOS with a single 'admin' user.
- [`vmac clone`](#vmac-clone): Make a new VM from an existing one (or one of its snapshots) in seconds instead of a fresh install.
- [`vmac ui`](#vmac-ui): Open the VMac settings window.
- [`vmac start`](#vmac-start): Start a VM (in the background unless --foreground). Resumes a suspended VM where it left off.
- [`vmac stop`](#vmac-stop): Stop a VM: a clean shutdown, or a suspend if performance.stopAction is suspend.
- [`vmac restart`](#vmac-restart): Shut the VM down cleanly and start it again (same window mode).
- [`vmac pause`](#vmac-pause): Freeze the VM in memory (CPU stops; `vmac resume` continues).
- [`vmac resume`](#vmac-resume): Continue a paused VM. (A suspended VM resumes with `vmac start`.)
- [`vmac suspend`](#vmac-suspend): Save the VM's full state to disk and quit; `vmac start` continues exactly where it left off.
- [`vmac view`](#vmac-view): Show a running VM in a window (or fullscreen).
- [`vmac hide`](#vmac-hide): Close a running VM's window; it keeps running headless.
- [`vmac input-mode`](#vmac-input-mode): Show or set who may control a running VM: shared, api (view-only for you) or user (agents locked out).
- [`vmac status`](#vmac-status): Show a VM's state, address and resources.
- [`vmac list`](#vmac-list): List VMs (below this folder, plus registered ones unless VMAC_SCOPE=strict).
- [`vmac info`](#vmac-info): Print the VM's full configuration (vmac.json).
- [`vmac logs`](#vmac-logs): Show the VM host process log.
- [`vmac delete`](#vmac-delete): Delete a VM's disks, snapshots and settings (other files in its folder are kept).
- [`vmac perf`](#vmac-perf): Performance settings, last measurements, host conditions and suggestions.
- [`vmac disk`](#vmac-disk): Show, add, grow, remove or move a VM's disks, and rank the drives new disks go on.
- [`vmac share`](#vmac-share): Share host folders with the guest (read-only unless --rw).
- [`vmac net`](#vmac-net): Network rules, port forwards and the traffic log (network mode vmac).
- [`vmac screen`](#vmac-screen): Look at a running VM's screen: screenshots, text (OCR), waiting for changes.
- [`vmac input`](#vmac-input): Control a running VM's mouse and keyboard.
- [`vmac exec`](#vmac-exec): Run a command inside the VM and print its output.
- [`vmac ssh`](#vmac-ssh): Open an interactive shell in the VM.
- [`vmac cp`](#vmac-cp): Copy a file into or out of the VM (prefix guest paths with vm:).
- [`vmac clipboard`](#vmac-clipboard): Read or set the guest's clipboard (text).
- [`vmac mcp`](#vmac-mcp): Run an MCP server on stdin/stdout for LLM agents (scope: VMs at or below this folder).
- [`vmac llm`](#vmac-llm): Set up LLM agents (Claude Code and others) to use the VMs in this folder.
- [`vmac config`](#vmac-config): Show or change a VM's settings.
- [`vmac storage`](#vmac-storage): Choose which drives vmac may use and see how they rank.
- [`vmac snapshot`](#vmac-snapshot): Instant APFS snapshots of a stopped VM.
- [`vmac reset`](#vmac-reset): Wipe the VM back to the freshly created state ('clean' snapshot).
- [`vmac ipsw`](#vmac-ipsw): Manage cached macOS installers.
- [`vmac doctor`](#vmac-doctor): Check this Mac, the build and storage for problems.
- [`vmac completion`](#vmac-completion): Print a shell completion script for zsh, bash or fish.

## `vmac create`

Create a new VM folder and install a clean macOS with a single 'admin' user.

```
vmac create <name> [options]
```

```text
Makes <parent>/<name>/ holding the config, a random password (credentials.json) and keys.
Disk images go on the fastest drive in the storage pool (see `vmac storage list`).
Examples:
  vmac create dev
  vmac create big --memory 6G --disk 120G --display 2560x1600@144
  vmac create tiny --disk 50G --drives ed256gb --locale it_IT --timezone Europe/Rome
  vmac create bot --profile agent      # headless agent VM: small display, stop = suspend
```

| Argument | Description |
|---|---|
| `<name>` | VM name; also the folder name. |
| `--in <in>` | Parent folder (default: current folder). |
| `--cpu <cpu>` | CPU cores (capped; default: half the host, at least 2). |
| `--memory <memory>` | Memory, e.g. 4G (capped at host RAM − 2G). |
| `--disk <disk>` | Total disk size, e.g. 64G (default). Overflow beyond the fastest drive becomes data volumes. |
| `--data <data>` | Extra data disk SIZE[@DRIVE], repeatable. |
| `--drives <drives>` | Drives for the disks, highest priority first (names, UUIDs or 'internal', comma-separated; any mounted APFS drive). The boot disk goes on the first with room, overflow on the next. Saved as the VM's drive list (`vmac disk drives`). |
| `--drive-order <drive-order>` | Sort the drives (from --drives, or the storage pool) first: speed, free, capacity or name. |
| `--display <display>` | Display WIDTHxHEIGHT[@PPI] or 'native'. |
| `--macos <macos>` | macOS installer: 'latest', a cached build, or a path to an .ipsw. Default: `latest`. |
| `--password <password>` | Password for 'admin' (default: random, saved in credentials.json). |
| `--full-name <full-name>` | Full name for the account. |
| `--sudo-nopasswd` | Let 'admin' use sudo without a password (opt-in). |
| `--locale <locale>` | Locale, e.g. en_US, it_IT. |
| `--language <language>` | Preferred languages, comma-separated, e.g. en-US,it. |
| `--timezone <timezone>` | Time zone, e.g. Europe/Rome, or 'auto' (same as this Mac). |
| `--keyboard-layout <keyboard-layout>` | Keyboard layouts, comma-separated (default: U.S.). |
| `--units <units>` | Units: metric or imperial. |
| `--hostname <hostname>` | Guest host name (default: VM name). |
| `--appearance <appearance>` | light or dark. |
| `--no-automation-defaults` | Skip automation-friendly guest defaults (autocorrect off, no sleep, …). |
| `--network <network>` | vmac (default: vmac's router, internet but not this Mac or the LAN), nat (Apple's NAT) or none. One of: `vmac`, `nat`, `none`, `bridged`. |
| `--allow <allow>` | Network rule (mode vmac): let the guest reach an address, CIDR, name, host or lan. Repeatable. |
| `--block <block>` | Network rule (mode vmac): block an address, CIDR, name or internet. Repeatable. |
| `--forward <forward>` | Port forward (mode vmac): [BIND:]HOSTPORT:GUESTPORT, e.g. 8080:80. Repeatable. |
| `--share <share>` | Share a host folder: PATH[:rw] (read-only unless :rw), repeatable. |
| `--no-audio` | No audio device. |
| `--profile <profile>` | Performance profile: agent, balanced (default) or desktop (see `vmac perf profiles`). One of: `agent`, `balanced`, `desktop`, `custom`. |
| `--no-warm-snapshot` | Skip the warm-up boot before the clean snapshot (saves 5–15 min; every reset then replays first-boot jobs). |
| `--override <override>` | Lift a soft cap: cpu, memory, disk, display, non-apfs-disks. Repeatable. |
| `--keep-ipsw` | Keep the installer after creating (faster next create). |
| `--dry-run` | Show what would be created without creating anything. |
| `--from <from>` | Copy an existing VM instead of installing: NAME or NAME:SNAPSHOT (like `vmac clone`, plus the hardware, display, profile, network, share and region options). |
| `--json` | Machine-readable JSON output. |

## `vmac clone`

Make a new VM from an existing one (or one of its snapshots) in seconds instead of a fresh install.

```
vmac clone <source> <name> [options]
```

```text
Disks on the same drive become APFS clones: instant, and they share space until either VM writes. The clone
gets its own machine ID, MAC address, API token and host name (set at its first start), the same account and
password, and a `clean` snapshot of its own. Clone a snapshot to copy a running or suspended VM.
  vmac clone dev bot
  vmac clone dev bot --snapshot clean --in ~/agents
  vmac clone dev big --drive internal        # copy the disks to another drive
```

| Argument | Description |
|---|---|
| `<source>` | The VM to copy: a name from `vmac list` or a path. |
| `<name>` | Name of the new VM; also its folder name. |
| `--in <in>` | Parent folder for the new VM (default: current folder). |
| `--snapshot <snapshot>` | Copy this snapshot of the source instead of its current disks. |
| `--drive <drive>` | Put the disks on this drive (copies instead of cloning). |
| `--override <override>` | Lift a cap: disk. Repeatable. |
| `--dry-run` | Show what would happen without doing it. |
| `--json` | Machine-readable JSON output. |

## `vmac ui`

Open the VMac settings window.

```
vmac ui [options]
```

```text
Lists your VMs (registered ones and those below the current folder) with their state and a live
thumbnail, and edits every vmac.json setting with the same checks as `vmac config set`.
Start, stop and create run the same commands you'd type.
```

| Argument | Description |
|---|---|
| `--foreground` | Run in this terminal instead of detaching (for debugging). |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac start`

Start a VM (in the background unless --foreground). Resumes a suspended VM where it left off.

```
vmac start [options]
```

| Argument | Description |
|---|---|
| `--window` | Show the VM in a window. |
| `--fullscreen` | Fullscreen takeover (⌃⌥⌘F to leave). |
| `--headless` | No window (default unless the config says otherwise). |
| `--recovery` | Boot into macOS Recovery. |
| `--foreground` | Stay attached to this terminal; Ctrl-C stops the VM. |
| `--input-mode <input-mode>` | Who may send input: shared, api (view-only for you) or user (agents locked out). One of: `shared`, `api`, `user`. |
| `--view-only` | Same as --input-mode api: watch an agent without bumping it. |
| `--screen <screen>` | Host screen for the window: external, main, a number or a monitor name (see `vmac view --list-screens`). |
| `--wait <wait>` | Return only once the guest is ready: running, ssh or desktop. |
| `--timing` | Wait for the desktop and print how long each start-up phase took. |
| `--discard-state` | Throw away a suspended session and boot fresh. |
| `--without-data` | Attach only the boot disk (e.g. when a data disk's drive isn't connected). |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac stop`

Stop a VM: a clean shutdown, or a suspend if performance.stopAction is suspend.

```
vmac stop [options]
```

```text
With `performance.stopAction: suspend` (the agent profile), stop saves the session and the next
`vmac start` resumes it with apps still open. --shutdown always shuts down; --force cuts power.
```

| Argument | Description |
|---|---|
| `--force` | Stop immediately, like pulling the plug. |
| `--shutdown` | Shut down even if the stop action is suspend. |
| `--timeout <timeout>` | Seconds to wait. Default: `150`. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac restart`

Shut the VM down cleanly and start it again (same window mode).

```
vmac restart [options]
```

| Argument | Description |
|---|---|
| `--force` | Cut power instead of a clean shutdown. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac pause`

Freeze the VM in memory (CPU stops; `vmac resume` continues).

```
vmac pause [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac resume`

Continue a paused VM. (A suspended VM resumes with `vmac start`.)

```
vmac resume [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac suspend`

Save the VM's full state to disk and quit; `vmac start` continues exactly where it left off.

```
vmac suspend [options]
```

```text
The saved state is as large as the VM's memory. Changing cpu/memory before starting again discards it.
```

| Argument | Description |
|---|---|
| `--timeout <timeout>` | Seconds to wait. Default: `180`. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac view`

Show a running VM in a window (or fullscreen).

```
vmac view [options]
```

```text
With an external monitor the VM can own the whole display, like a second computer:
  vmac view --fullscreen --screen external
(macOS setting "Displays have separate Spaces" must be on, or the other screen goes blank.)
```

| Argument | Description |
|---|---|
| `--fullscreen` | Fullscreen takeover (⌃⌥⌘F to leave). |
| `--screen <screen>` | Host screen: external, main, a number or a monitor name. |
| `--list-screens` | List this Mac's screens and exit. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac hide`

Close a running VM's window; it keeps running headless.

```
vmac hide [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac input-mode`

Show or set who may control a running VM: shared, api (view-only for you) or user (agents locked out).

```
vmac input-mode [<mode>] [options]
```

```text
⌃⌥⌘I in the VM window toggles view-only. --save also makes the mode the default for future starts.
```

| Argument | Description |
|---|---|
| `<mode>` | shared, api or user (omit to show the current mode). One of: `shared`, `api`, `user`. |
| `--save` | Also store it in vmac.json as the default. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac status`

Show a VM's state, address and resources.

```
vmac status [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac list`

List VMs (below this folder, plus registered ones unless VMAC_SCOPE=strict).

```
vmac list [options]
```

| Argument | Description |
|---|---|
| `--json` | Machine-readable JSON output. |

## `vmac info`

Print the VM's full configuration (vmac.json).

```
vmac info [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac logs`

Show the VM host process log.

```
vmac logs [options]
```

| Argument | Description |
|---|---|
| `--follow, -f` | Keep printing new lines. |
| `-n, --lines <lines>` | Number of lines. Default: `40`. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac delete`

Delete a VM's disks, snapshots and settings (other files in its folder are kept).

```
vmac delete [options]
```

| Argument | Description |
|---|---|
| `--yes` | Don't ask for confirmation. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac perf`

Performance settings, last measurements, host conditions and suggestions.

```
vmac perf <subcommand>
```

Subcommands: [`show`](#vmac-perf-show), [`bench`](#vmac-perf-bench), [`profiles`](#vmac-perf-profiles).

### `vmac perf show`

Show the VM's performance settings, last timings and suggestions.

```
vmac perf show [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac perf bench`

Measure the VM: idle load, command and screenshot latency, suspend/resume and a cold start.

```
vmac perf bench [options]
```

```text
Starts the VM if needed (headless) and leaves it running. Results go to .vmac/bench.json and are
compared with the previous run. Takes about 4 minutes; --quick skips suspend/resume and the cold start.
Close other heavy apps first: on an 8 GB Mac, host swapping dominates every number.
```

| Argument | Description |
|---|---|
| `--quick` | Skip suspend/resume and the cold start. |
| `--no-cold` | Skip the cold start. |
| `--label <label>` | A note stored with the result, e.g. "lean guest on". |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac perf profiles`

List the performance profiles and what each one sets.

```
vmac perf profiles [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac disk`

Show, add, grow, remove or move a VM's disks, and rank the drives new disks go on.

```
vmac disk <subcommand>
```

Subcommands: [`list`](#vmac-disk-list), [`add`](#vmac-disk-add), [`grow`](#vmac-disk-grow), [`remove`](#vmac-disk-remove), [`move`](#vmac-disk-move), [`drives`](#vmac-disk-drives).

### `vmac disk list`

List the VM's disks: size, space used and drive.

```
vmac disk list [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac disk add`

Add a data disk (a separate volume in the guest, linked as ~/Storage).

```
vmac disk add <size> [options]
```

```text
The VM must be off. The image is sparse: it only takes space as the guest writes. The guest formats it
as APFS at its next start and links it into the admin's home folder (~/Storage, ~/Storage 2, …).
  vmac disk add 100G
  vmac disk add 200G --drive ed256gb --label Builds
```

| Argument | Description |
|---|---|
| `<size>` | Size, e.g. 100G. |
| `--drive <drive>` | Drive: a name from `vmac storage list`, a volume UUID, or 'internal' (default: the first of the VM's drives with room, see `vmac disk drives`). |
| `--label <label>` | Volume name in the guest (default: VMac Data, VMac Data 2, …). |
| `--override <override>` | Lift a cap: disk (bigger than the drive's usable space). Repeatable. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac disk grow`

Make a disk bigger; the guest grows its volume into the new space at the next start.

```
vmac disk grow <disk> <size> [options]
```

```text
The VM must be off. On the boot disk, macOS's recovery partition sits at the end, so vmac moves it to the
new end first (keeping it intact) and verifies the result; a copy-on-write backup of the image is put
back if anything fails. Shrinking isn't supported. Snapshots keep the old size.
  vmac disk grow boot 96G
  vmac disk grow data-1 +50G
```

| Argument | Description |
|---|---|
| `<disk>` | boot, data-1, data-2… |
| `<size>` | New size (96G) or how much to add (+32G). |
| `--override <override>` | Lift a cap: disk (bigger than the drive's usable space). Repeatable. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac disk remove`

Remove a data disk and delete its image (and its snapshots). Its contents are lost.

```
vmac disk remove <disk> [options]
```

| Argument | Description |
|---|---|
| `<disk>` | data-1, data-2… (see `vmac disk list`). |
| `--yes` | Don't ask for confirmation. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac disk move`

Move disk images (and their snapshots) to another drive, e.g. the internal SSD.

```
vmac disk move <drive> [options]
```

```text
The VM must be stopped (not suspended). The copy keeps the image sparse, is verified, and only then
replaces the old one. Snapshots move too and keep sharing space with the disk. A boot disk on the
internal SSD is typically several times faster than on a USB drive (`vmac perf` suggests it).
  vmac disk move internal
  vmac disk move ed256gb --disk data-1
```

| Argument | Description |
|---|---|
| `<drive>` | Target drive: a name from `vmac storage list`, a volume UUID, or 'internal'. |
| `--disk <disk>` | Which disk: boot (default), data-1, data-2…, or all. Default: `boot`. |
| `--no-verify` | Skip reading the copy back to compare it (faster, less safe). |
| `--keep-old` | Keep the old image instead of deleting it. |
| `--force` | Move even if the target has less free space than the vmac reserve afterwards. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac disk drives`

Choose and rank the drives a VM puts new disks on.

```
vmac disk drives <subcommand>
```

```text
New disks go on the first drive in the list with room; when it's full, the next one is used. That covers
the boot disk and overflow at `vmac create`, and `vmac disk add`. Existing disks stay where they are
(`vmac disk move` moves them). Any mounted APFS drive can be listed, not only pooled ones; a drive that
isn't connected is skipped. With no list the VM uses the storage pool, fastest first ("automatic").
Removing every drive is allowed, but the VM won't start (and can't get new disks) until one is added.
  vmac disk drives                         # the VM's drives in order (--all adds the others)
  vmac disk drives set ed256gb internal    # use these, in this order
  vmac disk drives add T7 --at 1           # put T7 first
  vmac disk drives move internal --to 1
  vmac disk drives sort free               # by free space (or speed, capacity, name)
  vmac disk drives auto                    # back to the storage pool, fastest first
Changes apply to the next disk placed; the VM can be running.
```

Subcommands: [`show`](#vmac-disk-drives-show), [`set`](#vmac-disk-drives-set), [`add`](#vmac-disk-drives-add), [`remove`](#vmac-disk-drives-remove), [`move`](#vmac-disk-drives-move), [`sort`](#vmac-disk-drives-sort), [`auto`](#vmac-disk-drives-auto).

#### `vmac disk drives show`

Show the VM's drives in priority order.

```
vmac disk drives show [options]
```

| Argument | Description |
|---|---|
| `--all` | Also list the drives this VM doesn't use. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

#### `vmac disk drives set`

Use exactly these drives, in this order.

```
vmac disk drives set <drives>… [options]
```

| Argument | Description |
|---|---|
| `<drives>…` | Drives, highest priority first: names from `vmac storage list`, volume UUIDs, or 'internal'. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

#### `vmac disk drives add`

Add a drive to the VM's list (last, or at a position).

```
vmac disk drives add <drive> [options]
```

| Argument | Description |
|---|---|
| `<drive>` | Drive: a name from `vmac storage list`, a volume UUID, or 'internal'. |
| `--at <at>` | Position, 1 = highest priority (default: last). |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

#### `vmac disk drives remove`

Stop putting new disks on a drive (its existing disks stay).

```
vmac disk drives remove <drive> [options]
```

```text
Removing the last drive leaves the VM with none: it won't start until you add one.
```

| Argument | Description |
|---|---|
| `<drive>` | Drive name, volume UUID, or 'internal'. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

#### `vmac disk drives move`

Move a drive to another position in the list.

```
vmac disk drives move <drive> [options]
```

| Argument | Description |
|---|---|
| `<drive>` | Drive name, volume UUID, or 'internal'. |
| `--to <to>` | New position, 1 = highest priority. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

#### `vmac disk drives sort`

Sort the VM's drives by speed, free space, capacity or name.

```
vmac disk drives sort <order> [options]
```

```text
Sorting writes the order once; rearrange it afterwards with `move`. Drives that aren't connected go last.
```

| Argument | Description |
|---|---|
| `<order>` | speed (fastest first), free (most free space first), capacity (largest first) or name. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

#### `vmac disk drives auto`

Forget the list: use the storage pool, fastest first.

```
vmac disk drives auto [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac share`

Share host folders with the guest (read-only unless --rw).

```
vmac share <subcommand>
```

```text
The guest sees each shared folder under /Volumes/My Shared Files/<name>.
  vmac share add ~/src --rw
  vmac share add ~/Downloads/assets --name assets
  vmac share set assets --rw          # change access (or --read-only, --rename NEW)
  vmac share remove assets
A running VM gets the change at once if it started with at least one shared folder; otherwise at its next start.
```

Subcommands: [`list`](#vmac-share-list), [`add`](#vmac-share-add), [`set`](#vmac-share-set), [`remove`](#vmac-share-remove).

### `vmac share list`

List the shared folders.

```
vmac share list [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac share add`

Share a host folder with the guest.

```
vmac share add <path> [options]
```

| Argument | Description |
|---|---|
| `<path>` | Host folder. |
| `--name <name>` | Name in the guest (default: the folder's name). |
| `--rw` | Let the guest change files (default: read-only). |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac share set`

Change a shared folder: its access or its name in the guest.

```
vmac share set <name> [options]
```

```text
  vmac share set assets --rw              let the guest change files
  vmac share set assets --read-only       back to read-only
  vmac share set assets --rename art      now /Volumes/My Shared Files/art
```

| Argument | Description |
|---|---|
| `<name>` | Share name, as `vmac share list` shows it. |
| `--rw` | Let the guest change files. |
| `--read-only` | Make it read-only. |
| `--rename <rename>` | New name in the guest. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac share remove`

Stop sharing a folder (by its name in `vmac share list`).

```
vmac share remove <name> [options]
```

| Argument | Description |
|---|---|
| `<name>` | Share name. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac net`

Network rules, port forwards and the traffic log (network mode vmac).

```
vmac net <subcommand>
```

```text
With network mode vmac (the default for new VMs) the guest reaches the internet but not this Mac or your LAN.
  vmac net allow github.com            # a name covers its subdomains
  vmac net block internet              # allow-list mode: only what you allow
  vmac net allow 192.168.1.20          # one LAN address; `allow lan` for all of it, `allow host` for this Mac
  vmac net forward 8080:80             # this Mac's 127.0.0.1:8080 reaches the guest's port 80
  vmac net log -f                      # watch connections, blocks and lookups
Rules: the longest matching address prefix wins; a name rule beats an address rule, but a name never opens
this Mac or the LAN. The guest sees this Mac as host.vmac.internal once you `allow host`.
```

Subcommands: [`show`](#vmac-net-show), [`allow`](#vmac-net-allow), [`block`](#vmac-net-block), [`remove`](#vmac-net-remove), [`reset`](#vmac-net-reset), [`forward`](#vmac-net-forward), [`log`](#vmac-net-log), [`test`](#vmac-net-test).

### `vmac net show`

Show the mode, rules, forwards and counters.

```
vmac net show [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net allow`

Allow addresses, CIDRs, names, or host / lan / internet.

```
vmac net allow <targets>… [options]
```

| Argument | Description |
|---|---|
| `<targets>…` | What to allow, e.g. github.com 10.0.0.5 192.168.1.0/24 host lan internet. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net block`

Block addresses, CIDRs, names, or host / lan / internet.

```
vmac net block <targets>… [options]
```

| Argument | Description |
|---|---|
| `<targets>…` | What to block, e.g. example.com 1.2.3.4 internet. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net remove`

Drop your rules for these targets (back to the built-in behavior).

```
vmac net remove <targets>… [options]
```

| Argument | Description |
|---|---|
| `<targets>…` | Targets as `vmac net` lists them. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net reset`

Drop all your rules (forwards stay).

```
vmac net reset [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net forward`

Forward ports from this Mac to the guest (TCP).

```
vmac net forward [<forwards>…] [options]
```

```text
  vmac net forward 8080:80               this Mac's 127.0.0.1:8080 → the guest's port 80
  vmac net forward 0.0.0.0:2222:22       also reachable from your LAN
  vmac net forward --remove 8080         stop forwarding (by host port or as listed)
  vmac net forward                       list them
```

| Argument | Description |
|---|---|
| `<forwards>…` | [BIND:]HOSTPORT:GUESTPORT |
| `--remove <remove>` | Stop a forward (its host port, or as listed). Repeatable. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net log`

Show the traffic log: connections, blocks and lookups.

```
vmac net log [options]
```

| Argument | Description |
|---|---|
| `-n, --lines <lines>` | Lines to show. Default: `40`. |
| `-f, --follow` | Keep printing new lines. |
| `--on` | Turn logging on. |
| `--off` | Turn logging off. |
| `--blocked` | Only blocked traffic. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac net test`

Say whether the guest may reach an address or name, and why.

```
vmac net test <target> [options]
```

| Argument | Description |
|---|---|
| `<target>` | An address or a name. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac screen`

Look at a running VM's screen: screenshots, text (OCR), waiting for changes.

```
vmac screen <subcommand>
```

```text
Coordinates default to "shot" space: pixels of the screenshots vmac hands out (1280 px wide unless
you ask for another size; the last screenshot taken sets the scale). Use --space px for the guest's
own framebuffer pixels or --space norm for 0…1.
```

Subcommands: [`shot`](#vmac-screen-shot), [`size`](#vmac-screen-size), [`text`](#vmac-screen-text), [`find`](#vmac-screen-find), [`wait`](#vmac-screen-wait).

### `vmac screen shot`

Save a screenshot.

```
vmac screen shot [options]
```

| Argument | Description |
|---|---|
| `--output, -o <output>` | Output file, or - for stdout (default: ./<vm>-screen.<ext>). |
| `--format <format>` | png or jpeg (default jpeg). One of: `png`, `jpeg`. |
| `--max-width <max-width>` | Downscale to at most this many pixels wide (default 1280). |
| `--full` | Full resolution (same as --max-width 0). |
| `--quality <quality>` | JPEG quality 1–100 (default 80). |
| `--region <region>` | Only this part of the screen: x,y,width,height (in --space units). |
| `--space <space>` | Space for --region: shot, px or norm. One of: `shot`, `px`, `norm`. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac screen size`

Show the guest screen size in each coordinate space.

```
vmac screen size [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac screen text`

Read the text on screen (on-device OCR).

```
vmac screen text [options]
```

| Argument | Description |
|---|---|
| `--region <region>` | Only this part of the screen: x,y,width,height. |
| `--space <space>` | Space for --region and the reported boxes: shot, px or norm. One of: `shot`, `px`, `norm`. |
| `--boxes` | Print each line's position too. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac screen find`

Find text on screen and print where it is (center x, y).

```
vmac screen find <text> [options]
```

```text
Exits with status 2 when the text isn't on screen. Example: vmac input click $(vmac screen find Continue)
```

| Argument | Description |
|---|---|
| `<text>` | Text to look for (case-insensitive). |
| `--all` | Print every match, not just the best one. |
| `--space <space>` | Space for the reported position: shot, px or norm. One of: `shot`, `px`, `norm`. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac screen wait`

Wait until text appears or disappears, or the screen changes or settles.

```
vmac screen wait [options]
```

```text
Exits with status 5 on timeout.
```

| Argument | Description |
|---|---|
| `--text <text>` | Wait until this text is on screen. |
| `--gone <gone>` | Wait until this text is gone. |
| `--stable <stable>` | Wait until the screen hasn't changed for this long (e.g. 1s). |
| `--change` | Wait until the screen changes. |
| `--desktop` | Wait until the guest desktop is up (past the boot screen) and settled. |
| `--timeout <timeout>` | Give up after this long (default 30s). Default: `30s`. |
| `--screenshot <screenshot>` | Save a screenshot here when done. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac input`

Control a running VM's mouse and keyboard.

```
vmac input <subcommand>
```

```text
Coordinates are in "shot" space by default: the pixels of vmac's screenshots (see `vmac screen`).
Refused with status 8 when the user has locked agents out (`vmac input-mode user`).
```

Subcommands: [`click`](#vmac-input-click), [`move`](#vmac-input-move), [`down`](#vmac-input-down), [`up`](#vmac-input-up), [`drag`](#vmac-input-drag), [`scroll`](#vmac-input-scroll), [`type`](#vmac-input-type), [`key`](#vmac-input-key), [`batch`](#vmac-input-batch).

### `vmac input click`

Click at x y.

```
vmac input click <x> <y> [options]
```

| Argument | Description |
|---|---|
| `<x>` | Horizontal position (screenshot pixels unless --space says otherwise). |
| `<y>` | Vertical position. |
| `--right` | Right click. |
| `--middle` | Middle click. |
| `--double` | Double click. |
| `--triple` | Triple click. |
| `--mods <mods>` | Modifiers to hold, e.g. cmd or cmd,shift. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input move`

Move the pointer to x y.

```
vmac input move <x> <y> [options]
```

| Argument | Description |
|---|---|
| `<x>` | Horizontal position (screenshot pixels unless --space says otherwise). |
| `<y>` | Vertical position. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input down`

Press a mouse button at x y (and keep it held).

```
vmac input down <x> <y> [options]
```

| Argument | Description |
|---|---|
| `<x>` | Horizontal position (screenshot pixels unless --space says otherwise). |
| `<y>` | Vertical position. |
| `--right` | Right button. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input up`

Release a mouse button at x y.

```
vmac input up <x> <y> [options]
```

| Argument | Description |
|---|---|
| `<x>` | Horizontal position (screenshot pixels unless --space says otherwise). |
| `<y>` | Vertical position. |
| `--right` | Right button. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input drag`

Drag from x1 y1 to x2 y2 with the left button.

```
vmac input drag <x1> <y1> <x2> <y2> [options]
```

| Argument | Description |
|---|---|
| `<x1>` | Start x. |
| `<y1>` | Start y. |
| `<x2>` | End x. |
| `<y2>` | End y. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input scroll`

Scroll by lines (positive --dy shows content further down).

```
vmac input scroll [<at>…] [options]
```

```text
Example: vmac input scroll 640 400 --dy 10
```

| Argument | Description |
|---|---|
| `<at>…` | Optional x y to scroll at. |
| `--dy <dy>` | Lines down (negative: up). |
| `--dx <dx>` | Lines right (negative: left). |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input type`

Type text into the focused app (- reads it from stdin).

```
vmac input type <text> [options]
```

```text
Characters the guest keyboard layout can't produce (emoji, other scripts) are pasted via the guest clipboard.
```

| Argument | Description |
|---|---|
| `<text>` | Text to type (characters the keyboard can't produce are pasted). |
| `--delay <delay>` | Pause between keystrokes in ms (default 15). |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input key`

Press keys or chords in order, e.g. cmd+space, return, cmd+shift+4.

```
vmac input key <keys>… [options]
```

```text
Modifiers: cmd, ctrl, opt/alt, shift, fn. Keys: letters, digits, return, tab, space, escape, delete, left/right/up/down, home/end, pageup/pagedown, f1–f20, and names like comma or plus.
```

| Argument | Description |
|---|---|
| `<keys>…` | One or more keys or chords. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac input batch`

Run several input steps from a JSON file (- for stdin) in one go.

```
vmac input batch <file> [options]
```

```text
Format: {"steps": [{"pointer": {"action": "click", "x": 100, "y": 200}}, {"type": {"text": "hi"}},
{"key": {"keys": ["return"]}}, {"wait": {"text": "Saved"}}, {"sleepMs": 500}]}
```

| Argument | Description |
|---|---|
| `<file>` | JSON file, or - for stdin. |
| `--space <space>` | Coordinate space: shot (default), px or norm. One of: `shot`, `px`, `norm`. |
| `--screenshot <screenshot>` | Save a screenshot taken just after the action. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac exec`

Run a command inside the VM and print its output.

```
vmac exec [<command>…] [options]
```

```text
Examples: vmac exec -- sw_vers
          vmac exec --gui -- open -a TextEdit      (GUI apps need the desktop session)
```

| Argument | Description |
|---|---|
| `--root` | Run as root (uses the admin password from credentials.json). |
| `--gui` | Run inside the logged-in desktop session (needed to launch apps or use the GUI). |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |
| `<command>…` | Command to run (after --). |

## `vmac ssh`

Open an interactive shell in the VM.

```
vmac ssh [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac cp`

Copy a file into or out of the VM (prefix guest paths with vm:).

```
vmac cp <source> <destination> [options]
```

```text
Examples: vmac cp notes.txt vm:Desktop/notes.txt   vmac cp vm:/tmp/out.log .
```

| Argument | Description |
|---|---|
| `<source>` | What to copy: a host path, or vm:PATH for a guest path. |
| `<destination>` | Where to: vm:PATH (relative paths start in the guest home) or a host path. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac clipboard`

Read or set the guest's clipboard (text).

```
vmac clipboard <subcommand>
```

Subcommands: [`get`](#vmac-clipboard-get), [`set`](#vmac-clipboard-set).

### `vmac clipboard get`

Print the guest clipboard.

```
vmac clipboard get [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac clipboard set`

Set the guest clipboard (- reads stdin).

```
vmac clipboard set <text> [options]
```

| Argument | Description |
|---|---|
| `<text>` | Text to put on the guest clipboard. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac mcp`

Run an MCP server on stdin/stdout for LLM agents (scope: VMs at or below this folder).

```
vmac mcp
```

```text
Agents launch this themselves; `vmac llm install` writes the .mcp.json that tells Claude Code how.
Manual setup for other clients: command `vmac`, args ["mcp"], working directory = the project.
```

## `vmac llm`

Set up LLM agents (Claude Code and others) to use the VMs in this folder.

```
vmac llm <subcommand>
```

Subcommands: [`install`](#vmac-llm-install), [`uninstall`](#vmac-llm-uninstall), [`prompt`](#vmac-llm-prompt).

### `vmac llm install`

Write the skill, .mcp.json and agent pointers into this folder.

```
vmac llm install [options]
```

```text
Run it in the folder you open Claude Code in (the VM folder or a project above it). With no part
flags it writes the skill and .mcp.json, and adds the pointer to CLAUDE.md / AGENTS.md only if those
files already exist. Agents only ever reach VMs at or below this folder.
--global puts the skill in ~/.claude/skills instead (scope still follows the agent's folder).
```

| Argument | Description |
|---|---|
| `--skill` | The Claude Code skill (.claude/skills/vmac/SKILL.md). |
| `--mcp` | The MCP server entry in .mcp.json. |
| `--claude-md` | A pointer block in CLAUDE.md (created if missing). |
| `--agents-md` | A pointer block in AGENTS.md, for other agents (created if missing). |
| `--global` | Install the skill for all projects (~/.claude/skills/vmac). |
| `--dir <dir>` | Project folder (default: current folder). |
| `--json` | Machine-readable JSON output. |

### `vmac llm uninstall`

Remove what `vmac llm install` wrote (all parts unless you name some).

```
vmac llm uninstall [options]
```

| Argument | Description |
|---|---|
| `--skill` | The Claude Code skill (.claude/skills/vmac/SKILL.md). |
| `--mcp` | The MCP server entry in .mcp.json. |
| `--claude-md` | A pointer block in CLAUDE.md (created if missing). |
| `--agents-md` | A pointer block in AGENTS.md, for other agents (created if missing). |
| `--global` | Remove the global skill (~/.claude/skills/vmac). |
| `--dir <dir>` | Project folder (default: current folder). |
| `--json` | Machine-readable JSON output. |

### `vmac llm prompt`

Print the agent guide (the skill text), e.g. to paste into another agent's instructions.

```
vmac llm prompt [options]
```

| Argument | Description |
|---|---|
| `--json` | Machine-readable JSON output. |

## `vmac config`

Show or change a VM's settings.

```
vmac config <subcommand>
```

Subcommands: [`show`](#vmac-config-show), [`keys`](#vmac-config-keys), [`get`](#vmac-config-get), [`set`](#vmac-config-set), [`edit`](#vmac-config-edit), [`apply`](#vmac-config-apply).

### `vmac config show`

Print vmac.json.

```
vmac config show [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac config keys`

List the settings `config set` takes, with their values and what they accept.

```
vmac config keys [<filter>] [options]
```

```text
vmac config keys                 every setting
vmac config keys network         settings starting with network
vmac config keys network.mode    one setting in detail
vmac config keys --all           also those fixed at creation
```

| Argument | Description |
|---|---|
| `<filter>` | Only settings starting with this. |
| `--all` | Include settings fixed at creation. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac config get`

Print one setting, e.g. `vmac config get display.width`.

```
vmac config get <key> [options]
```

| Argument | Description |
|---|---|
| `<key>` | Dotted path, e.g. memory or display.width. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac config set`

Change settings: `vmac config set cpu=4 memory=6G display.width=2560`.

```
vmac config set <pairs>… [options]
```

```text
Changes apply on the next start. Caps are checked; use --override to lift a soft cap.
```

| Argument | Description |
|---|---|
| `<pairs>…` | key=value pairs |
| `--override <override>` | Lift a soft cap (cpu, memory, display). Repeatable. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac config edit`

Open vmac.json in $EDITOR and validate it.

```
vmac config edit [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac config apply`

Re-apply region and guest defaults to a running VM (the same script `create` runs), plus any pending disk steps.

```
vmac config apply [options]
```

```text
Use after changing region or guest settings, or to give an older VM newer automation defaults.
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac storage`

Choose which drives vmac may use and see how they rank.

```
vmac storage <subcommand>
```

Subcommands: [`list`](#vmac-storage-list), [`add`](#vmac-storage-add), [`remove`](#vmac-storage-remove), [`default`](#vmac-storage-default), [`bench`](#vmac-storage-bench).

### `vmac storage list`

Show mounted drives, their speed rank and free space.

```
vmac storage list [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac storage add`

Add a drive to the pool (name, UUID or mount path).

```
vmac storage add <drive> [options]
```

| Argument | Description |
|---|---|
| `<drive>` | Drive name, volume UUID or mount path (see `vmac storage list`). |
| `--json` | Machine-readable JSON output. |

### `vmac storage remove`

Remove a drive from the pool (existing VMs keep their disks).

```
vmac storage remove <drive> [options]
```

| Argument | Description |
|---|---|
| `<drive>` | Drive name, volume UUID or mount path (see `vmac storage list`). |
| `--json` | Machine-readable JSON output. |

### `vmac storage default`

Prefer this drive when speeds are equal.

```
vmac storage default <drive> [options]
```

| Argument | Description |
|---|---|
| `<drive>` | Drive name, volume UUID or mount path (see `vmac storage list`). |
| `--json` | Machine-readable JSON output. |

### `vmac storage bench`

Measure drive speed (writes and deletes a 1G test file).

```
vmac storage bench [<drive>] [options]
```

| Argument | Description |
|---|---|
| `<drive>` | Drive name (default: every writable APFS drive). |
| `--json` | Machine-readable JSON output. |

## `vmac snapshot`

Instant APFS snapshots of a stopped VM.

```
vmac snapshot <subcommand>
```

Subcommands: [`create`](#vmac-snapshot-create), [`list`](#vmac-snapshot-list), [`restore`](#vmac-snapshot-restore), [`delete`](#vmac-snapshot-delete).

### `vmac snapshot create`

Snapshot the stopped VM.

```
vmac snapshot create <name> [options]
```

| Argument | Description |
|---|---|
| `<name>` | Snapshot name. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac snapshot list`

List snapshots.

```
vmac snapshot list [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac snapshot restore`

Roll the stopped VM back to a snapshot (current disk contents are lost).

```
vmac snapshot restore <name> [options]
```

| Argument | Description |
|---|---|
| `<name>` | Snapshot name. |
| `--yes` | Don't ask for confirmation. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac snapshot delete`

Delete a snapshot.

```
vmac snapshot delete <name> [options]
```

| Argument | Description |
|---|---|
| `<name>` | Snapshot name. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac reset`

Wipe the VM back to the freshly created state ('clean' snapshot).

```
vmac reset [options]
```

| Argument | Description |
|---|---|
| `--yes` | Don't ask for confirmation. |
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

## `vmac ipsw`

Manage cached macOS installers.

```
vmac ipsw <subcommand>
```

Subcommands: [`list`](#vmac-ipsw-list), [`latest`](#vmac-ipsw-latest), [`fetch`](#vmac-ipsw-fetch), [`prune`](#vmac-ipsw-prune).

### `vmac ipsw list`

Show cached installers on all drives.

```
vmac ipsw list [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac ipsw latest`

Show the newest macOS this Mac can run.

```
vmac ipsw latest [options]
```

| Argument | Description |
|---|---|
| `--vm <vm>` | VM folder path or name (default: current folder, or the one VM below it). |
| `--json` | Machine-readable JSON output. |

### `vmac ipsw fetch`

Download the latest installer (resumable) to the slowest pooled drive with room.

```
vmac ipsw fetch [options]
```

| Argument | Description |
|---|---|
| `--drive <drive>` | Drive to download to. |
| `--json` | Machine-readable JSON output. |

### `vmac ipsw prune`

Delete cached installers (and partial downloads).

```
vmac ipsw prune [options]
```

| Argument | Description |
|---|---|
| `--yes` | Don't ask for confirmation. |
| `--json` | Machine-readable JSON output. |

## `vmac doctor`

Check this Mac, the build and storage for problems.

```
vmac doctor [options]
```

| Argument | Description |
|---|---|
| `--json` | Machine-readable JSON output. |

## `vmac completion`

Print a shell completion script for zsh, bash or fish.

```
vmac completion <shell>
```

```text
  zsh:   mkdir -p ~/.zfunc && vmac completion zsh > ~/.zfunc/_vmac
         then in ~/.zshrc, before compinit: fpath=(~/.zfunc $fpath)
  bash:  vmac completion bash > ~/.vmac-completion.bash && echo 'source ~/.vmac-completion.bash' >> ~/.bashrc
  fish:  vmac completion fish > ~/.config/fish/completions/vmac.fish
```

| Argument | Description |
|---|---|
| `<shell>` | zsh, bash or fish. |
