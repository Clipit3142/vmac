import Foundation
import Virtualization

/// Owns one VZVirtualMachine on the main queue and reports when it stops.
@MainActor
public final class VMRunner: NSObject, VZVirtualMachineDelegate {
    public let vm: VZVirtualMachine
    public let bundle: VMBundle
    public private(set) var stopError: Error?
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopped = false

    /// The `network: vmac` router, running while the VM does.
    public private(set) var router: NetRouter?
    /// Problems the router reported when it started (a forward whose port is taken).
    public private(set) var networkProblems: [String] = []

    public init(bundle: VMBundle, configuration: VZVirtualMachineConfiguration, router: NetRouter? = nil) {
        self.bundle = bundle
        self.vm = VZVirtualMachine(configuration: configuration)
        self.router = router
        super.init()
        vm.delegate = self
    }

    /// Builds the machine (and its router, for `network: vmac`) from the config.
    public convenience init(bundle: VMBundle, config cfg: VMConfig, drives: [Drive]) throws {
        let router = cfg.network.mode == .vmac ? try NetRouter(bundle: bundle, spec: cfg.network) : nil
        self.init(bundle: bundle, configuration: try MachineBuilder.build(bundle, config: cfg, drives: drives, router: router), router: router)
    }

    private func startNetwork() {
        if let r = router { networkProblems = r.start() }
    }

    public var isRunning: Bool { vm.state == .running || vm.state == .paused || vm.state == .starting }

    public func start(provisioning: VZMacGuestProvisioningOptions? = nil, recovery: Bool = false) async throws {
        let opts = VZMacOSVirtualMachineStartOptions()
        opts.startUpFromMacOSRecovery = recovery
        if let p = provisioning {
            do { try opts.setGuestProvisioning(p) } catch {
                throw VMacError(.usage, "invalid account settings: \(error.localizedDescription)")
            }
        }
        stopped = false
        startNetwork()
        do { try await vm.start(options: opts) } catch {
            router?.stop()
            throw VMacError(.virtualization, "VM failed to start: \(error.localizedDescription)")
        }
    }

    /// Suspends until the VM stops (guest shutdown, error, or forceStop).
    public func waitUntilStopped() async {
        if stopped || vm.state == .stopped || vm.state == .error { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    /// Waits up to `seconds`; returns true if the VM stopped in time.
    public func waitUntilStopped(timeout seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if stopped || vm.state == .stopped || vm.state == .error { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return stopped || vm.state == .stopped
    }

    public func forceStop() async {
        guard vm.canStop else { return }
        try? await vm.stop()
        markStopped(nil)
    }

    public func pause() async throws {
        guard vm.canPause else { throw VMacError(.wrongState, "the VM can't be paused right now (\(stateName))") }
        try await vm.pause()
    }

    public func resume() async throws {
        guard vm.canResume else { throw VMacError(.wrongState, "the VM can't be resumed right now (\(stateName))") }
        try await vm.resume()
    }

    /// Pauses (if needed) and writes the full machine state to `url`. The VM stays paused afterwards.
    public func saveState(to url: URL) async throws {
        if vm.state == .running { try await pause() }
        try? FileManager.default.removeItem(at: url)
        do { try await vm.saveMachineStateTo(url: url) } catch {
            throw VMacError(.virtualization, "couldn't save the VM's state: \(error.localizedDescription)")
        }
    }

    /// Restores a saved state into this (stopped) VM and resumes it.
    public func restoreState(from url: URL) async throws {
        stopped = false
        startNetwork()
        do { try await vm.restoreMachineStateFrom(url: url) } catch {
            router?.stop()
            let ns = error as NSError
            let under = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { " [\($0.domain) \($0.code)]" } ?? ""
            throw VMacError(.virtualization, "couldn't restore the saved state: \(error.localizedDescription) (\(ns.domain) \(ns.code))\(under)")
        }
        try await vm.resume()
    }

    public var stateName: String {
        switch vm.state {
        case .stopped: "stopped"
        case .running: "running"
        case .paused: "paused"
        case .error: "error"
        case .starting: "starting"
        case .pausing: "pausing"
        case .resuming: "resuming"
        case .stopping: "stopping"
        case .saving: "saving"
        case .restoring: "restoring"
        @unknown default: "unknown"
        }
    }

    /// Asks the guest to shut down (like pressing the power button).
    public func requestStop() -> Bool {
        guard vm.canRequestStop else { return false }
        return (try? vm.requestStop()) != nil
    }

    private func markStopped(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        stopError = error
        router?.stop()
        let w = stopWaiters
        stopWaiters = []
        w.forEach { $0.resume() }
    }

    // VZ calls the delegate on the VM's queue, which is the main queue here.
    public nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated { markStopped(nil) }
    }

    public nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MainActor.assumeIsolated { markStopped(error) }
    }
}
