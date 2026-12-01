import Foundation

// Host processes need the real main thread for AppKit and the VM's main-queue callbacks, so they start
// here synchronously instead of inside ArgumentParser's async main (see HostEntry).
let arguments = CommandLine.arguments
if arguments.count >= 2, arguments[1] == "__host" {
    HostEntry.main(Array(arguments.dropFirst(2)))
}
if arguments.count >= 2, arguments[1] == "__ui" {
    UIEntry.main(Array(arguments.dropFirst(2)))
}

Task { @MainActor in
    await VMacCLI.main()
    exit(0)
}
dispatchMain()
