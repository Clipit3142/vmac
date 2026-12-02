import ArgumentParser
import Foundation
import VMacCore


struct VMacCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vmac",
        abstract: "Create and run macOS virtual machines in any folder.",
        discussion: """
        A VM is a folder: `vmac create dev` makes ./dev with everything inside it.
        Commands find the VM from --vm, $VMAC_VM, the current folder, or the single VM folder below it.
        """,
        version: "0.1.0",
        subcommands: [
            Create.self, Clone.self, UICmd.self, Start.self, Stop.self, Restart.self, Pause.self, Resume.self, Suspend.self,
            ViewCmd.self, Hide.self, InputModeCmd.self, Status.self, ListCmd.self, Info.self, Logs.self, Delete.self,
            PerfCmd.self, DiskCmd.self, ShareCmd.self, NetCmd.self, ScreenCmd.self, InputCmd.self, Exec.self, SSH.self, Cp.self, ClipboardCmd.self, MCPCmd.self, LLMCmd.self,
            ConfigCmd.self, StorageCmd.self, SnapshotCmd.self, Reset.self, IPSWCmd.self, Doctor.self, Completion.self,
        ]
    )
}

struct Globals: ParsableArguments {
    @Option(name: .long, help: "VM folder path or name (default: current folder, or the one VM below it).")
    var vm: String?

    @Flag(name: .long, help: "Machine-readable JSON output.")
    var json = false

    func bundle() throws -> VMBundle { try Discovery().resolve(vm) }
}

/// Runs a command body, turning VMacError into a clean message and the right exit code.
@MainActor
func handle(json: Bool = false, _ body: @MainActor () async throws -> Void) async throws {
    do { try await body() } catch let e as VMacError {
        if json {
            Output.json(["error": ["code": "\(e.kind)", "message": e.message, "hint": e.hint ?? ""]])
        } else {
            FileHandle.standardError.write(Data("error: \(e.message)\n".utf8))
            if let h = e.hint { FileHandle.standardError.write(Data("hint: \(h)\n".utf8)) }
        }
        throw ExitCode(e.exitCode)
    }
}

enum Output {
    static func json<T: Encodable>(_ value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(value) { print(String(decoding: d, as: UTF8.self)) }
    }

    static func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    /// Left-aligned columns.
    static func table(_ rows: [[String]], header: [String]) {
        let all = [header] + rows
        let widths = (0..<header.count).map { i in all.map { $0[i].count }.max() ?? 0 }
        for (n, r) in all.enumerated() {
            let line = r.enumerated().map { i, c in i == r.count - 1 ? c : c.padding(toLength: widths[i], withPad: " ", startingAt: 0) }
            print(line.joined(separator: "  "))
            if n == 0 { continue }
        }
    }
}

/// `--json` for commands that don't act on a VM (storage, ipsw, llm).
struct JSONOption: ParsableArguments {
    @Flag(name: .long, help: "Machine-readable JSON output.") var json = false
}

extension Output {
    struct Done: Encodable {
        var message: String
        var warnings: [String]?
        var notes: [String]?
        var details: [String: String]?
    }

    /// A command's outcome: the message (then warnings and notes) for people, or one JSON object with --json.
    static func done(_ json: Bool, _ message: String, warnings: [String] = [], notes: [String] = [], details: [String: String] = [:]) {
        if json {
            Output.json(Done(message: message, warnings: warnings.isEmpty ? nil : warnings, notes: notes.isEmpty ? nil : notes,
                             details: details.isEmpty ? nil : details))
            return
        }
        print(message)
        warnings.forEach { print("warning: \($0)") }
        notes.forEach { print("note: \($0)") }
    }

    /// Asks before something that can't be undone. With --json nobody is there to answer, so --yes is required.
    static func confirm(_ question: String, yes: Bool, json: Bool) throws -> Bool {
        if yes { return true }
        if json { throw VMacError(.usage, "this needs confirmation; pass --yes along with --json") }
        print(question + " [y/N] ", terminator: "")
        fflush(stdout)
        guard readLine()?.lowercased().hasPrefix("y") == true else { print("cancelled"); return false }
        return true
    }
}

extension ByteSize: ExpressibleByArgument {
    public init?(argument: String) { self.init(parsing: argument) }
}

extension Resolution: ExpressibleByArgument {
    public init?(argument: String) { self.init(parsing: argument) }
}

extension NetworkMode: ExpressibleByArgument {}
extension WindowMode: ExpressibleByArgument {}
extension InputMode: ExpressibleByArgument {}
extension PerfProfile: ExpressibleByArgument {}
extension StopAction: ExpressibleByArgument {}

struct Completion: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print a shell completion script for zsh, bash or fish.",
        discussion: """
          zsh:   mkdir -p ~/.zfunc && vmac completion zsh > ~/.zfunc/_vmac
                 then in ~/.zshrc, before compinit: fpath=(~/.zfunc $fpath)
          bash:  vmac completion bash > ~/.vmac-completion.bash && echo 'source ~/.vmac-completion.bash' >> ~/.bashrc
          fish:  vmac completion fish > ~/.config/fish/completions/vmac.fish
        """)
    @Argument(help: "zsh, bash or fish.") var shell: String
    func run() throws {
        guard let sh = CompletionShell(rawValue: shell.lowercased()) else {
            throw ValidationError("unknown shell '\(shell)': use zsh, bash or fish")
        }
        print(VMacCLI.completionScript(for: sh))
    }
}
