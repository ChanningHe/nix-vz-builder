import Foundation
import Virtualization

enum VMConfig {
    /// Assemble the VZ configuration for one ephemeral build VM.
    static func make(request: BuildRequest, options: Options, network: Bool, console: ConsoleRelay) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = options.cpus
        config.memorySize = options.memoryBytes

        let bootLoader = VZLinuxBootLoader(kernelURL: options.kernelURL)
        bootLoader.initialRamdiskURL = options.initramfsURL
        // The guest RTC has second granularity, leaving the guest clock up
        // to 1s behind the host; host-written virtiofs mtimes then appear
        // "in the future" and make warns about clock skew. The init sets
        // the clock from this value plus a small lead instead.
        let now = UInt64(Date().timeIntervalSince1970)
        var commandLine = ["console=hvc0", "panic=-1", "nvb.now=\(now)"]
        if options.debug {
            commandLine.append("nvb.debug=1")
        } else {
            commandLine.append("quiet")
        }
        if request.system == "x86_64-linux" {
            commandLine.append("nvb.rosetta=1")
        }
        if network {
            commandLine.append("nvb.net=1")
            let nic = VZVirtioNetworkDeviceConfiguration()
            nic.attachment = VZNATNetworkDeviceAttachment()
            config.networkDevices = [nic]
        }
        bootLoader.commandLine = commandLine.joined(separator: " ")
        config.bootLoader = bootLoader

        // Guest console -> CRLF-normalizing relay -> our stdout, which Nix
        // attaches to the build log pty.
        let serialPort = VZVirtioConsoleDeviceSerialPortConfiguration()
        serialPort.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil,
            fileHandleForWriting: console.guestOutputHandle
        )
        config.serialPorts = [serialPort]

        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        var shares: [VZDirectorySharingDeviceConfiguration] = [
            directoryShare(tag: "nix-store", path: request.realStoreDir, readOnly: false),
            directoryShare(tag: "nvb-top", path: request.topTmpDir, readOnly: false),
        ]
        if request.system == "x86_64-linux" {
            shares.append(try rosettaShare())
        }
        config.directorySharingDevices = shares

        do {
            try config.validate()
        } catch {
            throw NVBError("invalid VM configuration: \(error.localizedDescription)")
        }
        return config
    }

    private static func directoryShare(tag: String, path: String, readOnly: Bool) -> VZVirtioFileSystemDeviceConfiguration {
        let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        device.share = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: URL(fileURLWithPath: path), readOnly: readOnly)
        )
        return device
    }

    private static func rosettaShare() throws -> VZVirtioFileSystemDeviceConfiguration {
        switch VZLinuxRosettaDirectoryShare.availability {
        case .notInstalled:
            throw NVBError("Rosetta is required for x86_64-linux builds but is not installed; run: softwareupdate --install-rosetta")
        case .notSupported:
            throw NVBError("Rosetta is not supported on this machine; x86_64-linux builds are unavailable")
        case .installed:
            break
        @unknown default:
            break
        }
        let device = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
        device.share = try VZLinuxRosettaDirectoryShare()
        return device
    }
}
