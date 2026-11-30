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

    public init(bundle: VMBundle, configuration: VZVirtualMachineConfiguration) {
        self.bundle = bundle
        self.vm = VZVirtualMachine(configuration: configuration)
        super.init()
        vm.delegate = self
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
        do { try await vm.start(options: opts) } catch {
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

    /// Asks the guest to shut down (like pressing the power button).
    public func requestStop() -> Bool {
        guard vm.canRequestStop else { return false }
        return (try? vm.requestStop()) != nil
    }

    private func markStopped(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        stopError = error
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
