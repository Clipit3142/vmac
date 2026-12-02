import Foundation

/// Text handed to LLM agents: the MCP server's `instructions`, the Claude Code skill and the AGENTS.md
/// pointer (PLAN.md §12). Kept in code so the binary, the skill and the tests can't drift apart.
public enum LLMGuide {
    public static let markerBegin = "<!-- vmac:begin -->"
    public static let markerEnd = "<!-- vmac:end -->"

    /// Short version, sent by `vmac mcp` at initialize.
    public static let mcpInstructions = """
    vmac drives macOS virtual machines that live in this project folder. You only ever see VMs at or below \
    the folder the server started in.
    Loop: observe (screenshot, or screen_text for cheaper text with click coordinates) → act (one step) → \
    verify (screenshot_after on the action, or wait_for). Never assume an action worked.
    Coordinates are pixels of the screenshots this server returns (1280 px wide by default); screen_text and \
    find_text return coordinates in the same space, so you can click their centers directly.
    Prefer run_command (a shell in the guest, as the VM's admin user) over clicking whenever the task can be \
    done from a shell: it's faster and exact. Use open to launch apps or URLs.
    If the VM is stopped, vm_start boots it and waits for the desktop (about a minute, or seconds when it \
    resumes a suspended session).
    """

    /// The skill body (SKILL.md without its front matter).
    public static let skillBody = """
    # vmac: using the macOS VM in this folder

    This project contains a macOS virtual machine run by `vmac`. You can see its screen and drive its
    keyboard and mouse through the `vmac` MCP tools (preferred) or the `vmac` CLI. The VM is a disposable
    sandbox: you may install, change and break things inside it. The admin user inside the VM is `admin`.

    ## Ground rules
    - Only VMs at or below this folder are yours. Don't go looking for others, and don't touch the VM's
      folder contents (`vmac.json`, `.vmac/`, disk images) by hand — use the tools.
    - Ask before anything that leaves the VM: sending email or messages, signing in to the user's real
      accounts, purchases, posting online.
    - Don't share host folders with the VM (`vmac share add`), or add, grow or clone disks, unless the user
      asks: a shared folder gives the VM access to the user's files.
    - The VM's network may be limited on purpose (`vmac net`): don't loosen it (`vmac net allow`, `vmac net
      forward`, another network mode) unless the user asks. When something in the VM can't connect,
      `vmac net log --blocked` says what was blocked and why; tell the user what would need allowing.
    - If a tool says the user locked agents out ("input mode: user"), stop driving and tell the user.
      Screenshots still work.
    - An orange border in the VM window tells the user an agent is typing. They may be watching.

    ## The loop: observe → act → verify
    1. **Observe.** `screenshot` for the picture; `screen_text` for all text with click coordinates
       (cheaper than an image, good for reading menus, dialogs and lists); `find_text` to locate one label.
    2. **Act**, one step at a time: `click`, `type_text`, `press_keys`, `scroll`, `drag`.
    3. **Verify.** Pass `screenshot_after: true` to the action, or `wait_for` (text appearing, text gone,
       screen settling). Never chain several blind actions and assume they all worked.

    ## Coordinates
    - x/y are pixels of the screenshots the tools return (1280 px wide unless you ask otherwise; the last
      full-screen screenshot sets the scale). `screen_text`/`find_text` use the same space: click the
      center they report.
    - The top-left is 0,0. The macOS menu bar is the top ~25 px at 1280 wide; the Dock is at the bottom.
    - Small targets: zoom in with `screenshot` + `region` [x, y, width, height] before clicking.

    ## Prefer the shell
    `run_command` runs `/bin/sh -c` in the guest as `admin` (or root with `root: true`). Use it whenever a
    task doesn't need the GUI: files, installs, `defaults write`, reading logs, `osascript`, checking state.
    `gui: true` runs it inside the logged-in desktop session (needed for `open`, `osascript` that talks
    to apps, `screencapture`). `read_file`/`write_file` move text in and out; `clipboard_get/set` reach
    the guest pasteboard; `open` launches an app (`TextEdit`), a file or a URL.

    ## Keyboard cheat sheet (press_keys)
    Chords are `+`-joined: `cmd+space` (Spotlight), `cmd+tab`, `cmd+q`, `cmd+w`, `cmd+n`, `cmd+s`,
    `cmd+shift+g` (Finder: go to folder), `cmd+comma` (settings), `cmd+a` / `cmd+c` / `cmd+v`, `escape`,
    `return`, `tab`, `delete`, `up`/`down`/`left`/`right`, `ctrl+fn+up` (Mission Control), `f1`…`f12`.
    Several keys in one call run in order: `["cmd+a", "delete"]`. `type_text` types any text (characters
    the keyboard can't produce are pasted).

    ## Waiting
    Apps take time to open and dialogs animate. Use `wait_for` instead of guessing:
    `text: "Save"` (appears), `gone: "Loading"`, `stable_ms: 800` (screen stops changing), `change: true`
    (anything changes), `desktop: true` (boot finished). Default timeout 10 s.

    ## Recovery
    - A click did nothing → take a screenshot; a sheet or dialog may be in front, or the window lost focus
      (click inside it first).
    - Stuck modal or menu → `escape`. Frozen app → `run_command` with `pkill -x AppName`.
    - First launch of an app may show a "what's new" or permissions dialog; read it with `screen_text`
      and dismiss it. Click "Don't Allow" on privacy prompts unless the task needs the permission.
    - VM stopped or unresponsive → `vm_status`, then `vm_start` (waits for the desktop) or
      `vm_stop` + `vm_start`. `vm_stop` with `force: true` cuts power (unsaved work in the VM is lost).
    - Some VMs suspend on `vm_stop` (stop action "suspend"): `vm_start` then resumes in seconds with apps
      still open. Pass `shutdown: true` for a real shutdown. If `vm_start` says the Mac is locked, a saved
      session can't be resumed until the user unlocks it: tell the user rather than discarding anything.

    ## Without MCP (CLI)
    Run from this folder, prefixed with `VMAC_SCOPE=strict` so only VMs here are reachable:
    `vmac status`, `vmac start --wait desktop`, `vmac screen shot -o shot.jpg`, `vmac screen text`,
    `vmac screen find "Save"`, `vmac input click 640 400 --screenshot after.jpg`, `vmac input type "hi"`,
    `vmac input key cmd+s`, `vmac screen wait --text Done`, `vmac exec -- sw_vers`,
    `vmac cp file.txt vm:Desktop/`, `vmac clipboard get`. Add `--json` for machine-readable output.
    """

    public static func skill(description: String = defaultSkillDescription) -> String {
        // Quoted: the description contains ": ", which a plain YAML scalar can't.
        let quoted = "\"" + description.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        return "---\nname: vmac\ndescription: \(quoted)\n---\n\n" + skillBody
    }

    public static let defaultSkillDescription =
        "Drive the macOS virtual machine in this project with vmac: see its screen, click, type and run shell " +
        "commands inside it. Use when a task involves the VM, testing or running something in a clean macOS, " +
        "or a GUI app inside the VM."

    /// Block appended to CLAUDE.md / AGENTS.md (between markers, so reinstalling replaces it).
    public static let pointer = """
    \(markerBegin)
    ## macOS VM (vmac)
    This folder contains a macOS virtual machine managed by `vmac`. To see or drive it, use the `vmac` MCP
    tools (configured in `.mcp.json`) and follow `.claude/skills/vmac/SKILL.md` (also printed by
    `vmac llm prompt`). Only VMs inside this folder are in scope.
    \(markerEnd)
    """

    /// Replaces the marked block in `text`, or appends it. Returns the new text.
    public static func upsertPointer(in text: String, block: String = pointer) -> String {
        if let r = markedRange(in: text) {
            return text.replacingCharacters(in: r, with: block)
        }
        let sep = text.isEmpty ? "" : text.hasSuffix("\n\n") ? "" : text.hasSuffix("\n") ? "\n" : "\n\n"
        return text + sep + block + "\n"
    }

    /// Removes the marked block (and the blank line before it). Returns nil when there was none.
    public static func removePointer(from text: String) -> String? {
        guard let r = markedRange(in: text) else { return nil }
        var out = text
        var lower = r.lowerBound
        var upper = r.upperBound
        if upper < out.endIndex, out[upper] == "\n" { upper = out.index(after: upper) }
        while lower > out.startIndex, out[out.index(before: lower)] == "\n",
              lower > out.index(after: out.startIndex), out[out.index(lower, offsetBy: -2)] == "\n" {
            lower = out.index(before: lower)
        }
        out.removeSubrange(lower..<upper)
        return out
    }

    static func markedRange(in text: String) -> Range<String.Index>? {
        guard let b = text.range(of: markerBegin), let e = text.range(of: markerEnd, range: b.upperBound..<text.endIndex) else { return nil }
        return b.lowerBound..<e.upperBound
    }

    /// Adds (or replaces) the vmac server in an `.mcp.json` document. Other servers and keys are kept.
    public static func mcpConfig(merging existing: Data?, command: String) throws -> Data {
        var root: [String: JSONValue] = [:]
        if let existing, !existing.isEmpty {
            guard let v = try? JSONDecoder().decode(JSONValue.self, from: existing), let o = v.object else {
                throw VMacError(.usage, ".mcp.json isn't a JSON object; fix or remove it first")
            }
            root = o
        }
        var servers = root["mcpServers"]?.object ?? [:]
        servers["vmac"] = ["type": "stdio", "command": .string(command), "args": ["mcp"]]
        root["mcpServers"] = .object(servers)
        return try prettyJSON(.object(root))
    }

    /// Removes the vmac server from an `.mcp.json` document. Returns nil when it had none.
    public static func mcpConfig(removingFrom existing: Data) throws -> Data? {
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: existing), var root = v.object,
              var servers = root["mcpServers"]?.object, servers["vmac"] != nil else { return nil }
        servers["vmac"] = nil
        root["mcpServers"] = .object(servers)
        return try prettyJSON(.object(root))
    }

    static func prettyJSON(_ v: JSONValue) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(v) + Data("\n".utf8)
    }
}
