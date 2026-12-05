import Foundation
import Virtualization

enum VMConfig {
    /// Assemble the VZ configuration for one ephemeral build VM.
    static func make(request: BuildRequest, options: Options, control: ControlDir, network: Bool, console: ConsoleRelay) throws -> VZVirtualMachineConfiguration {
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
        var commandLine = ["console=hvc0", "panic=-1", "nvb.now=\(now)", "nvb.scratch=\(options.scratchBytes)"]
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
            if let mac = buildUserMACAddress() {
                nic.macAddress = mac
            }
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

        // Backs the guest's swap only; its contents are worthless after the
        // build, so the host never needs to flush them.
        let scratch: VZDiskImageStorageDeviceAttachment
        do {
            scratch = try VZDiskImageStorageDeviceAttachment(
                url: control.scratchImage, readOnly: false,
                cachingMode: .automatic, synchronizationMode: .none)
        } catch {
            throw NVBError("cannot attach scratch image \(control.scratchImage.path): \(error.localizedDescription)")
        }
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: scratch)]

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

    /// Every VM gets a fresh NIC, and a random MAC takes a new DHCP lease from
    /// the host's /24 pool each time. Under the daemon each concurrent build
    /// runs as its own build user, so a MAC derived from the euid is never
    /// online twice and reuses its lease. Any other user (single-user store,
    /// tests) may run concurrent fetchers under one euid, so it stays random.
    private static func buildUserMACAddress() -> VZMACAddress? {
        let uid = geteuid()
        guard let entry = getpwuid(uid) else { return nil }
        let name = String(cString: entry.pointee.pw_name)
        guard name.hasPrefix("_nixbld") || name.hasPrefix("nixbld") else { return nil }
        let mac = String(format: "02:6e:76:62:%02x:%02x", (uid >> 8) & 0xff, uid & 0xff)
        return VZMACAddress(string: mac)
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
