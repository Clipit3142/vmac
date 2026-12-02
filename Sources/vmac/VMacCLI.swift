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
            ConfigCmd.self, StorageCmd.self, SnapshotCmd.self, Reset.self, IPSWCmd.self, Doctor.self,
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
