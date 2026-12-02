#!/usr/bin/env python3
"""Writes docs/CLI.md from `vmac --experimental-dump-help`.

Usage: scripts/cli-reference.py [path-to-vmac]   (default: vmac on PATH)
Run it after changing commands or help text; the conventions at the top are kept in this script.
"""
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "docs", "CLI.md")

INTRO = """# vmac command reference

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
"""


def load(binary):
    out = subprocess.run([binary, "--experimental-dump-help"], check=True, capture_output=True, text=True).stdout
    return json.loads(out)["command"]


def visible(items):
    return [i for i in items if i.get("shouldDisplay", True)]


def flag_names(a):
    names = []
    for n in a.get("names", []):
        names.append(("-" if n["kind"] == "short" else "--") + n["name"])
    return names


def spell(a):
    """The option as written on the command line, e.g. `--memory <memory>`."""
    kind = a["kind"]
    if kind == "positional":
        s = f"<{a['valueName']}>"
        return s + "…" if a.get("isRepeating") else s
    names = ", ".join(flag_names(a))
    if kind == "flag":
        return names
    return f"{names} <{a.get('valueName', 'value')}>"


def usage(path, cmd):
    parts = ["vmac"] + path
    if visible(cmd.get("subcommands", [])):
        parts.append("<subcommand>")
    for a in visible(cmd.get("arguments", [])):
        if a["kind"] == "positional":
            s = spell(a)
        else:
            continue
        parts.append(f"[{s}]" if a.get("isOptional") else s)
    if any(a["kind"] != "positional" and flag_names(a) not in (["-h", "--help"], ["--version"]) for a in visible(cmd.get("arguments", []))):
        parts.append("[options]")
    return " ".join(parts)


def esc(s):
    return s.replace("|", "\\|").replace("\n", " ")


def anchor(path):
    return "vmac-" + "-".join(path)


def emit(lines, path, cmd, depth):
    subs = visible(cmd.get("subcommands", []))
    args = [a for a in visible(cmd.get("arguments", []))
            if not (a["kind"] == "flag" and flag_names(a) in (["-h", "--help"], ["--version"]))]
    title = " ".join(["vmac"] + path)
    lines.append(f"{'#' * min(depth, 6)} `{title}`")
    lines.append("")
    if cmd.get("abstract"):
        lines.append(cmd["abstract"])
        lines.append("")
    lines.append("```")
    lines.append(usage(path, cmd))
    lines.append("```")
    lines.append("")
    if cmd.get("discussion"):
        lines.append("```text")
        lines.append(cmd["discussion"].rstrip())
        lines.append("```")
        lines.append("")
    if args:
        lines.append("| Argument | Description |")
        lines.append("|---|---|")
        for a in args:
            desc = esc(a.get("abstract", ""))
            if a.get("allValues"):
                desc += f" One of: {', '.join('`' + v + '`' for v in a['allValues'])}."
            if a.get("defaultValue") not in (None, "", "false"):
                desc += f" Default: `{a['defaultValue']}`."
            if a.get("isRepeating") and a["kind"] != "positional" and "repeatable" not in desc.lower():
                desc += " Repeatable."
            lines.append(f"| `{esc(spell(a))}` | {desc.strip()} |")
        lines.append("")
    if subs:
        lines.append("Subcommands: " + ", ".join(f"[`{s['commandName']}`](#{anchor(path + [s['commandName']])})" for s in subs) + ".")
        lines.append("")
    for s in subs:
        emit(lines, path + [s["commandName"]], s, depth + 1)


def main():
    binary = sys.argv[1] if len(sys.argv) > 1 else "vmac"
    root = load(binary)
    cmds = [c for c in visible(root.get("subcommands", [])) if c["commandName"] != "help"]
    lines = [INTRO.rstrip(), "", "## Commands", ""]
    for c in cmds:
        lines.append(f"- [`vmac {c['commandName']}`](#{anchor([c['commandName']])}): {c.get('abstract', '')}")
    lines.append("")
    for c in cmds:
        emit(lines, [c["commandName"]], c, 2)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w") as f:
        f.write("\n".join(lines).rstrip() + "\n")
    print(f"wrote {os.path.relpath(OUT, ROOT)} ({len(cmds)} commands)")


if __name__ == "__main__":
    main()
