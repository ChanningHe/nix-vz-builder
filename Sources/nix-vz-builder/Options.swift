import Foundation
import Virtualization

/// CLI options. Flags (passed via the `args` field of the external-builders
/// nix.conf entry) take precedence over NVB_* environment variables.
struct Options {
    var guestDir: String
    var cpus: Int
    var memoryBytes: UInt64
    var scratchBytes: Int
    var debug: Bool
    var buildRequestPath: String

    static let defaultCPUs = 4
    static let defaultMemoryBytes: UInt64 = 8 << 30
    static let defaultScratchBytes = 32 << 30
    /// The scratch image is a disk image (whole 512-byte sectors) and holds
    /// /build plus the new outputs; below this even trivial builds fail in
    /// ways that do not point at the limit.
    static let scratchGranularity = 1 << 20
    static let minimumScratchBytes = 64 << 20

    static func parse(_ arguments: [String]) throws -> Options {
        let environment = ProcessInfo.processInfo.environment
        var guestDir = environment["NVB_GUEST_DIR"]
        var cpus = try parseEnvInt(environment, "NVB_CPUS", default: defaultCPUs) { $0 > 0 }
        var memoryBytes = try parseEnvUInt(environment, "NVB_MEMORY_BYTES", default: defaultMemoryBytes) { $0 > 0 }
        var scratchBytes = try parseEnvInt(environment, "NVB_SCRATCH_BYTES", default: defaultScratchBytes) { $0 > 0 }
        var debug = environment["NVB_DEBUG"] == "1"

        var positional: [String] = []
        var iterator = arguments.makeIterator()
        while let arg = iterator.next() {
            switch arg {
            case "--guest-dir":
                guard let value = iterator.next() else { throw NVBError("--guest-dir requires a value") }
                guestDir = value
            case "--cpus":
                guard let value = iterator.next(), let n = Int(value), n > 0 else {
                    throw NVBError("--cpus requires a positive integer")
                }
                cpus = n
            case "--memory-bytes":
                guard let value = iterator.next(), let n = UInt64(value), n > 0 else {
                    throw NVBError("--memory-bytes requires a positive integer")
                }
                memoryBytes = n
            case "--scratch-bytes":
                guard let value = iterator.next(), let n = Int(value), n > 0 else {
                    throw NVBError("--scratch-bytes requires a positive integer")
                }
                scratchBytes = n
            case "--debug":
                debug = true
            default:
                guard !arg.hasPrefix("-") else { throw NVBError("unknown flag \(arg)") }
                positional.append(arg)
            }
        }

        // Nix appends the build.json path as the final argument.
        guard let requestPath = positional.last else {
            throw NVBError("usage: nix-vz-builder [--guest-dir DIR] [--cpus N] [--memory-bytes N] [--scratch-bytes N] [--debug] <build.json>")
        }
        guard let resolvedGuestDir = guestDir else {
            throw NVBError("no guest directory: pass --guest-dir or set NVB_GUEST_DIR")
        }

        return Options(
            guestDir: resolvedGuestDir,
            cpus: clampCPUs(cpus),
            memoryBytes: clampMemory(memoryBytes),
            scratchBytes: try roundScratch(scratchBytes),
            debug: debug,
            buildRequestPath: requestPath
        )
    }

    private static func parseEnvInt(_ env: [String: String], _ key: String, default fallback: Int, _ valid: (Int) -> Bool) throws -> Int {
        guard let raw = env[key] else { return fallback }
        guard let n = Int(raw), valid(n) else { throw NVBError("\(key) is not a valid value: \(raw)") }
        return n
    }

    private static func parseEnvUInt(_ env: [String: String], _ key: String, default fallback: UInt64, _ valid: (UInt64) -> Bool) throws -> UInt64 {
        guard let raw = env[key] else { return fallback }
        guard let n = UInt64(raw), valid(n) else { throw NVBError("\(key) is not a valid value: \(raw)") }
        return n
    }

    /// Rounds up to whole MiB and enforces the minimum.
    static func roundScratch(_ requested: Int) throws -> Int {
        guard requested >= minimumScratchBytes else {
            throw NVBError("--scratch-bytes (nix-darwin: scratchBytes) must be at least \(minimumScratchBytes) (64 MiB), got \(requested)")
        }
        let (padded, overflow) = requested.addingReportingOverflow(scratchGranularity - 1)
        guard !overflow else { throw NVBError("--scratch-bytes is too large: \(requested)") }
        return padded / scratchGranularity * scratchGranularity
    }

    static func clampCPUs(_ requested: Int) -> Int {
        min(max(requested, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
            VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    }

    static func clampMemory(_ requested: UInt64) -> UInt64 {
        min(max(requested, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
            VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    }

    var kernelURL: URL { URL(fileURLWithPath: guestDir).appendingPathComponent("Image") }
    var initramfsURL: URL { URL(fileURLWithPath: guestDir).appendingPathComponent("initramfs.cpio.gz") }
}
