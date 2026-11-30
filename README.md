# vmac

Create and run macOS virtual machines from the terminal with Apple's Virtualization.framework.
A VM is a folder; a fresh VM is a clean macOS install with a single `admin` user.

Design and roadmap: [PLAN.md](PLAN.md).

## Build and install

```bash
scripts/build.sh            # debug build → dist/VMac.app (ad-hoc signed with the virtualization entitlement)
scripts/install.sh          # release build → ~/Applications/VMac.app + ~/.local/bin/vmac
scripts/test.sh             # unit tests (builds outside ~/Desktop; see the script for why)
```

## Use

```bash
vmac doctor                         # check this Mac, the build, storage, installer cache
vmac storage list                   # drives, speed rank, usable space
vmac storage bench ed256gb          # measure a drive's real speed (refines the rank)

vmac create dev --in ~/VMs          # new VM folder ~/VMs/dev (≈20–40 min first time)
vmac create dev --dry-run           # show placement and resources without creating
vmac start --vm ~/VMs/dev --window  # boot it in a window (⌃⌥⌘F toggles fullscreen takeover)
vmac status                         # from inside ~/VMs/dev, or any folder above it
vmac exec -- sw_vers                # run a command in the guest
vmac ssh                            # interactive shell
vmac stop                           # graceful shutdown (--force cuts power)
vmac reset                          # wipe back to the freshly created state
vmac snapshot create before-test    # instant APFS snapshot (VM stopped)
vmac config set memory=6G cpu=4     # applies on next start; caps checked
vmac delete                         # remove disks, snapshots, password
```

Resources are capped to what this Mac can give (CPU: cores − 1, memory: RAM − 2G, disk: drive free space
minus a reserve, display: your largest screen). `--override memory` (or cpu, disk, display) lifts a soft cap
with a warning. Apple's hard limits (host RAM, 1 display, 2 running macOS VMs) can't be lifted.

## Status

Working: `doctor`, `storage`, `ipsw`, `create` (install + automatic admin account + region/settings + clean
snapshot), `start` (background or `--foreground`, headless/window/fullscreen), `stop`, `status`, `list`,
`info`, `config`, `exec`, `ssh`, `snapshot`, `reset`, `delete`.

Not yet: control socket and automation API (screenshots, clicks, typing), MCP server and LLM skill,
`view`/`hide` on a running VM, input modes, guest agent over vsock, keyboard layouts other than U.S.,
data-disk formatting in the guest, the vmac network router. See PLAN.md milestones P3–P9.
