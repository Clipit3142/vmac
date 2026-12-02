import ArgumentParser
import Foundation
import VMacCore

// `vmac llm …` (PLAN.md §12): hook a project up to LLM agents.

struct LLMCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "llm",
        abstract: "Set up LLM agents (Claude Code and others) to use the VMs in this folder.",
        subcommands: [Install.self, Uninstall.self, Prompt.self]
    )

    struct Parts: ParsableArguments {
        @Flag(name: .long, help: "The Claude Code skill (.claude/skills/vmac/SKILL.md).") var skill = false
        @Flag(name: .long, help: "The MCP server entry in .mcp.json.") var mcp = false
        @Flag(name: .customLong("claude-md"), help: "A pointer block in CLAUDE.md (created if missing).") var claudeMD = false
        @Flag(name: .customLong("agents-md"), help: "A pointer block in AGENTS.md, for other agents (created if missing).") var agentsMD = false

        var none: Bool { !skill && !mcp && !claudeMD && !agentsMD }
    }

    struct Install: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write the skill, .mcp.json and agent pointers into this folder.",
            discussion: """
            Run it in the folder you open Claude Code in (the VM folder or a project above it). With no part
            flags it writes the skill and .mcp.json, and adds the pointer to CLAUDE.md / AGENTS.md only if those
            files already exist. Agents only ever reach VMs at or below this folder.
            --global puts the skill in ~/.claude/skills instead (scope still follows the agent's folder).
            """
        )
        @OptionGroup var parts: Parts
        @Flag(name: .long, help: "Install the skill for all projects (~/.claude/skills/vmac).") var global = false
        @Option(name: .long, help: "Project folder (default: current folder).") var dir: String?
        @OptionGroup var opts: JSONOption

        func run() throws {
            try runSync(json: opts.json) {
                let root = LLMFiles.root(dir)
                let files = LLMFiles(root: root)
                let all = parts.none
                var done: [String] = []

                if global {
                    let url = LLMFiles.globalSkillURL
                    try LLMFiles.writeSkill(to: url)
                    done.append("skill   \(Paths.tildify(url.path))")
                    if parts.mcp {
                        Output.err("note: register the MCP server for all projects with:\n  claude mcp add --scope user vmac -- \(LLMFiles.vmacCommand) mcp")
                    }
                } else {
                    let vms = Discovery(cwd: root).findBelow(root)
                    if vms.isEmpty { Output.err("note: no VM in \(root.path) or below yet; agents will see one once you `vmac create` it here") }
                    if all || parts.skill {
                        try LLMFiles.writeSkill(to: files.skillURL)
                        done.append("skill   \(files.rel(files.skillURL))")
                    }
                    if all || parts.mcp {
                        try files.installMCP()
                        done.append("mcp     \(files.rel(files.mcpURL))  (command: \(LLMFiles.vmacCommand) mcp)")
                    }
                    for (url, forced) in [(files.claudeMD, parts.claudeMD), (files.agentsMD, parts.agentsMD)] {
                        let exists = FileManager.default.fileExists(atPath: url.path)
                        guard forced || (all && exists) else { continue }
                        try files.addPointer(to: url)
                        done.append("pointer \(files.rel(url))")
                    }
                }
                let note = !global && (all || parts.mcp) ? ["Claude Code asks once to approve the \"vmac\" server from .mcp.json; restart it if it's already open."] : []
                if opts.json { Output.json(["wrote": done.map { $0.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression) }, "notes": note]); return }
                for d in done { print("wrote \(d)") }
                note.forEach { print($0) }
            }
        }
    }

    struct Uninstall: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove what `vmac llm install` wrote (all parts unless you name some).")
        @OptionGroup var parts: Parts
        @Flag(name: .long, help: "Remove the global skill (~/.claude/skills/vmac).") var global = false
        @Option(name: .long, help: "Project folder (default: current folder).") var dir: String?
        @OptionGroup var opts: JSONOption

        func run() throws {
            try runSync(json: opts.json) {
                let files = LLMFiles(root: LLMFiles.root(dir))
                let all = parts.none
                var done: [String] = []
                if global {
                    if try LLMFiles.removeSkill(at: LLMFiles.globalSkillURL) { done.append(Paths.tildify(LLMFiles.globalSkillURL.path)) }
                } else {
                    if all || parts.skill, try LLMFiles.removeSkill(at: files.skillURL) { done.append(files.rel(files.skillURL)) }
                    if all || parts.mcp, try files.removeMCP() { done.append("vmac server in \(files.rel(files.mcpURL))") }
                    for (url, named) in [(files.claudeMD, parts.claudeMD), (files.agentsMD, parts.agentsMD)] where all || named {
                        if try files.removePointer(from: url) { done.append("pointer in \(files.rel(url))") }
                    }
                }
                if opts.json { Output.json(["removed": done]); return }
                print(done.isEmpty ? "nothing to remove" : done.map { "removed \($0)" }.joined(separator: "\n"))
            }
        }
    }

    struct Prompt: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the agent guide (the skill text), e.g. to paste into another agent's instructions.")
        @OptionGroup var opts: JSONOption
        func run() throws {
            if opts.json { Output.json(["prompt": LLMGuide.skillBody]) } else { print(LLMGuide.skillBody) }
        }
    }
}

/// Where `llm install` writes, and how.
struct LLMFiles {
    let root: URL

    var skillURL: URL { root.appendingPathComponent(".claude/skills/vmac/SKILL.md") }
    var mcpURL: URL { root.appendingPathComponent(".mcp.json") }
    var claudeMD: URL { root.appendingPathComponent("CLAUDE.md") }
    var agentsMD: URL { root.appendingPathComponent("AGENTS.md") }

    static var globalSkillURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills/vmac/SKILL.md")
    }

    static func root(_ dir: String?) -> URL {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        guard let dir else { return cwd.standardizedFileURL }
        let e = Paths.expandTilde(dir)
        return (e.hasPrefix("/") ? URL(fileURLWithPath: e) : cwd.appendingPathComponent(e)).standardizedFileURL
    }

    /// The command .mcp.json should run: the stable ~/.local/bin link from scripts/install.sh when it exists
    /// (it survives rebuilds), otherwise this binary.
    static var vmacCommand: String {
        let link = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/vmac").path
        if FileManager.default.isExecutableFile(atPath: link) { return link }
        return Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments[0]
    }

    func rel(_ u: URL) -> String {
        let p = u.path, r = root.path
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : p
    }

    static func writeSkill(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LLMGuide.skill().write(to: url, atomically: true, encoding: .utf8)
    }

    /// Removes the skill folder, but only if it's ours.
    static func removeSkill(at url: URL) throws -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        guard text.contains("\nname: vmac\n") else {
            throw VMacError(.usage, "\(url.path) wasn't written by vmac; leaving it alone")
        }
        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        return true
    }

    func installMCP() throws {
        let existing = try? Data(contentsOf: mcpURL)
        try LLMGuide.mcpConfig(merging: existing, command: Self.vmacCommand).write(to: mcpURL, options: .atomic)
    }

    func removeMCP() throws -> Bool {
        guard let existing = try? Data(contentsOf: mcpURL), let updated = try LLMGuide.mcpConfig(removingFrom: existing) else { return false }
        // Drop the file if vmac was all it held.
        if let v = try? JSONDecoder().decode(JSONValue.self, from: updated), v == ["mcpServers": [:]] {
            try FileManager.default.removeItem(at: mcpURL)
        } else {
            try updated.write(to: mcpURL, options: .atomic)
        }
        return true
    }

    func addPointer(to url: URL) throws {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try LLMGuide.upsertPointer(in: text).write(to: url, atomically: true, encoding: .utf8)
    }

    func removePointer(from url: URL) throws -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8), let out = LLMGuide.removePointer(from: text) else { return false }
        if out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try FileManager.default.removeItem(at: url)   // we created it; nothing else was in it
        } else {
            try out.write(to: url, atomically: true, encoding: .utf8)
        }
        return true
    }
}
