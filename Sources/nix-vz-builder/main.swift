import Foundation

// nix-vz-builder: an external builder (`external-builders` experimental
// feature) that realises Linux derivations on macOS inside an ephemeral
// Virtualization.framework VM.

func log(_ message: String) {
    FileHandle.standardError.write(Data("nix-vz-builder: \(message)\n".utf8))
}

func main() -> Int32 {
    // The store-integrity model depends on virtiofs ops running as the
    // unprivileged build user: the guest's root maps to our euid on the
    // host store. As root, a malicious guest could overwrite any registered
    // path. Refuse rather than silently weaken the boundary.
    guard geteuid() != 0 else {
        log("error: refusing to run as root; external builders must run as an unprivileged build user")
        return 1
    }
    do {
        let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
        let request = try BuildRequest.load(from: options.buildRequestPath)
        let debug: (String) -> Void = { if options.debug { log($0) } }
        let attrs = request.structuredAttrs(debug: debug)
        // Without /dev/kvm, qemu silently falls back to TCG and a NixOS test
        // crawls for hours instead of failing.
        if request.requiredSystemFeatures(structuredAttrs: attrs).contains("kvm") {
            throw NVBError("derivation requires system feature 'kvm', which this builder does not provide (no nested virtualization in the build VM)")
        }
        let network = request.isFixedOutput(structuredAttrs: attrs)
        let control = try ControlDir.create(for: request, options: options, network: network, debug: debug)
        let console = ConsoleRelay()
        let configuration = try VMConfig.make(request: request, options: options, control: control, network: network, console: console)
        console.start()
        // Always flush buffered guest output, including on VMM-level failure
        // where the tail usually explains the cause.
        defer { console.finish() }

        // Handshake: tell Nix the build environment is ready. Everything
        // after this byte is the build log.
        FileHandle.standardOutput.write(Data([0x02, 0x0A]))

        if options.debug {
            log("starting \(request.system) VM (cpus=\(options.cpus), memory=\(options.memoryBytes), network=\(network)) for \(request.outputs.values.sorted().first ?? "?")")
        }

        try VMRunner(configuration: configuration).run()

        guard let exitCode = control.readExitCode() else {
            log("guest stopped without reporting an exit code (boot or mount failure?); rerun with --debug (nix-darwin: programs.nix-vz-builder.debug = true) for the guest console")
            return 1
        }
        if exitCode != 0 {
            log("builder failed with exit code \(exitCode)")
            return (1...255).contains(exitCode) ? exitCode : 1
        }
        return 0
    } catch {
        log("error: \(error)")
        return 1
    }
}

exit(main())
