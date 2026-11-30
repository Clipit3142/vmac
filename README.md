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
vmac delete                         # remove disks, snapshots, password
```

Resources are capped to what this Mac can give (CPU: cores − 1, memory: RAM − 2G, disk: drive free space
minus a reserve, display: your largest screen). `--override memory` (or cpu, disk, display) lifts a soft cap
with a warning. Apple's hard limits (host RAM, 1 display, 2 running macOS VMs) can't be lifted.

While a VM runs, StorageGuard checks its drives every 10 seconds: below 2G free (or if a drive is
unplugged) the VM is paused so its disk can't be corrupted, and it resumes by itself once there's 4G free.

## Control socket

Each running VM serves HTTP/JSON on `<vm>/.vmac/control.sock` (owner-only; reaching the file is the
permission). The CLI uses it; so can scripts:

```bash
curl -s --unix-socket ~/VMs/dev/.vmac/control.sock http://vmac/v1/status
curl -s --unix-socket ~/VMs/dev/.vmac/control.sock http://vmac/v1/power -d '{"action":"pause"}'
curl -s --unix-socket ~/VMs/dev/.vmac/control.sock http://vmac/v1/window -d '{"mode":"window"}'
```

Endpoints so far: `GET /v1/status`, `POST /v1/power` (`stop`, `forceStop`, `pause`, `resume`, `suspend`),
`POST /v1/window` (`headless`, `window`, `fullscreen`), `POST /v1/input-mode` (`shared`, `api`, `user`).

## Window

| Key / menu | Effect |
|---|---|
| ⌃⌥⌘F | fullscreen takeover on/off (Dock and menu bar hidden, ⌘Tab etc. go to the VM) |
| ⌃⌥⌘I | view-only on/off: your keyboard and mouse stop reaching the VM so you can watch an agent |
| ⌘W | close the window, VM keeps running (`vmac view` brings it back) |
| close button / ⌘Q | shut the VM down cleanly |
| Input menu | Shared · View Only · Lock Agents Out |
| View menu | Match Guest to Window Size · Restore Configured Resolution |

While an agent sends input (P5), the window shows an orange border, an "agent" badge and a ghost cursor
where it last clicked.

## Status

Working: `doctor`, `storage`, `ipsw`, `create` (install + automatic admin account + region/settings + clean
snapshot), `start` (background or `--foreground`, headless/window/fullscreen, resumes suspended VMs),
`stop`, `restart`, `pause`, `resume`, `suspend`, `view`, `hide`, `status` (live), `list`, `info`, `logs`,
`config`, `exec`, `ssh`, `snapshot`, `reset`, `delete`, the control socket, StorageGuard, input modes
(`input-mode`, `start --view-only`, ⌃⌥⌘I) and the agent indicator (drawn; triggered by the P5 input API).

Not yet: screenshot/click/typing API, MCP server and LLM skill, guest agent over vsock, keyboard layouts
other than U.S., data-disk formatting in the guest, the settings window (`vmac ui`), the vmac network
router. See PLAN.md milestones P5–P10.
