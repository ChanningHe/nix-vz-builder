import Foundation
import Virtualization

/// Runs one ephemeral VM to completion. The guest powers itself off after
/// writing the exit-code file; a stop without that file is an
/// infrastructure failure, not a build failure.
final class VMRunner: NSObject, VZVirtualMachineDelegate {
    private let queue = DispatchQueue(label: "systems.nvb.vm")
    private let vm: VZVirtualMachine
    private let finished = DispatchSemaphore(value: 0)
    private var failure: Error?

    init(configuration: VZVirtualMachineConfiguration) {
        vm = VZVirtualMachine(configuration: configuration, queue: queue)
        super.init()
        queue.sync { vm.delegate = self }
    }

    /// Boot the VM and block until the guest stops. Throws on VMM-level
    /// failure or, when `timeoutSeconds > 0`, if the guest outlives it.
    /// Returns normally when the guest powered off.
    func run(timeoutSeconds: Int) throws {
        queue.async {
            self.vm.start { result in
                if case .failure(let error) = result {
                    self.failure = NVBError("VM failed to start: \(error.localizedDescription)")
                    self.finished.signal()
                }
            }
        }
        if timeoutSeconds > 0 {
            if finished.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
                queue.async { self.vm.stop { _ in } }
                throw NVBError("build VM exceeded timeout of \(timeoutSeconds)s")
            }
        } else {
            finished.wait()
        }
        if let failure {
            throw failure
        }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        finished.signal()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        failure = NVBError("VM stopped with error: \(error.localizedDescription)")
        finished.signal()
    }
}
