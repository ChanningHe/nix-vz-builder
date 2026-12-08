import Foundation

/// The control directory `<topTmpDir>/.nvb/` shared with the guest via the
/// "nvb-top" virtiofs share. The host writes `run.sh`, `outputs` (one store
/// path per line, for the guest's copy-out), the sparse `scratch.img` (the
/// guest's swap device) and, for builds with network access, the host's CA
/// bundle and `/etc/services`; the guest writes `exit-code` just before
/// powering off.
struct ControlDir {
    let path: URL

    var runScript: URL { path.appendingPathComponent("run.sh") }
    var exitCodeFile: URL { path.appendingPathComponent("exit-code") }
    var startedFile: URL { path.appendingPathComponent("started") }
    var outputsFile: URL { path.appendingPathComponent("outputs") }
    var scratchImage: URL { path.appendingPathComponent("scratch.img") }
    var caBundle: URL { path.appendingPathComponent("ca-certificates.crt") }
    var services: URL { path.appendingPathComponent("services") }

    static func create(for request: BuildRequest, options: Options, network: Bool, debug: (String) -> Void) throws -> ControlDir {
        let dir = URL(fileURLWithPath: request.topTmpDir).appendingPathComponent(".nvb")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let control = ControlDir(path: dir)
        // Clear stale state so the guest's crash-loop guard starts fresh and
        // we can never read a previous run's exit code.
        try? FileManager.default.removeItem(at: control.exitCodeFile)
        try? FileManager.default.removeItem(at: control.startedFile)
        let script = try makeRunScript(for: request, cpus: options.cpus)
        try script.data(using: .utf8)!.write(to: control.runScript)
        try makeOutputList(for: request).data(using: .utf8)!.write(to: control.outputsFile)
        try createSparseFile(at: control.scratchImage, size: options.scratchBytes)
        if network {
            try control.stageNetworkFiles(debug: debug)
        }
        return control
    }

    /// Nix's sandbox gives fixed-output builds the CA bundle it was
    /// configured with (NIX_SSL_CERT_FILE, else the standard path) and the
    /// host's /etc/services; fetchers that do not bring their own need them.
    private func stageNetworkFiles(debug: (String) -> Void) throws {
        let caCandidates = [ProcessInfo.processInfo.environment["NIX_SSL_CERT_FILE"], "/etc/ssl/certs/ca-certificates.crt"]
        try stage(caCandidates.compactMap { $0 }, as: caBundle, debug: debug)
        try stage(["/etc/services"], as: services, debug: debug)
    }

    /// Copies the first readable candidate's content, following symlinks:
    /// a link to a host path would dangle in the guest.
    private func stage(_ candidates: [String], as target: URL, debug: (String) -> Void) throws {
        for candidate in candidates {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: candidate)) else { continue }
            try data.write(to: target)
            return
        }
        debug("none of \(candidates) is readable; the build gets no \(target.lastPathComponent)")
    }

    /// The guest (as root) copies each output by its base name from the
    /// overlay's upper layer into the host store, so every entry must be a
    /// plain store path name directly under the store dir: no '/', no '.'
    /// or '..', no newline that would split a line.
    static func makeOutputList(for request: BuildRequest) throws -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+-._?=")
        let paths = request.outputs.values.sorted()
        for outputPath in paths {
            let name = outputPath.dropFirst(request.storeDir.count + 1)
            guard outputPath.hasPrefix(request.storeDir + "/"),
                  !name.isEmpty, name.first != ".", name.allSatisfy(allowed.contains) else {
                throw NVBError("unexpected output path: \(outputPath.debugDescription)")
            }
        }
        return paths.map { $0 + "\n" }.joined()
    }

    private static func createSparseFile(at url: URL, size: Int) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NVBError("cannot create scratch image \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
    }

    /// The exec script run by the guest init via `/bin/sh`. All quoting is
    /// done here so the guest needs no JSON parser — busybox sh is enough.
    ///
    /// Env var names are validated, not just quoted: shell quoting protects
    /// the shell, but `env NAME=VALUE` still parses its own argv, so a name
    /// beginning with '-' would be read as an env(1) flag (build abort) and
    /// a name containing '=' would mis-split. Such names never occur in real
    /// derivations; reject them rather than emit a broken script.
    ///
    /// NIX_BUILD_CORES is capped at the vCPU count: Nix sets it from the
    /// host's cores, and that many jobs in a guest with fewer vCPUs and fixed
    /// memory end in OOM kills. Nix's 0 means "all cores".
    ///
    /// Nix runs the builder with argv[0] set to its base name. env(1) cannot
    /// do that, so it starts a shell whose `exec -a` can. That shell resets
    /// a few variables when it starts and exports SHLVL, so before the exec
    /// each is set back to the derivation's value or unset.
    static func makeRunScript(for request: BuildRequest, cpus: Int) throws -> String {
        for key in request.env.keys {
            guard !key.isEmpty, key.first != "-",
                  !key.contains("="), !key.contains("\n"), !key.contains("\0") else {
                throw NVBError("invalid environment variable name: \(key.debugDescription)")
            }
        }
        var environment = request.env
        if let cores = environment["NIX_BUILD_CORES"] {
            let requested = Int(cores) ?? 0
            environment["NIX_BUILD_CORES"] = String(requested > 0 ? min(requested, cpus) : cpus)
        }
        let env = environment
            .sorted { $0.key < $1.key }
            .map { shellQuote("\($0.key)=\($0.value)") }
            .joined(separator: " \\\n  ")
        let restore = shellOwnedVariables
            .map { name in environment[name].map { "\(name)=\(shellQuote($0))" } ?? "unset \(name)" }
            .joined(separator: "; ")
        let launcher = "\(restore); exec -a \"$0\" \"$@\""
        let argv0 = request.builder.split(separator: "/").last.map(String.init) ?? request.builder
        let argv = ["/bin/sh", "-c", launcher, argv0, request.builder] + request.args
        return """
        #!/bin/sh
        cd \(shellQuote(request.tmpDirInSandbox)) || { echo "nvb: cannot enter build dir" >&2; exit 125; }
        exec /bin/env -i \\
          \(env) \\
          \(argv.map(shellQuote).joined(separator: " "))
        """
    }

    /// Variables busybox ash sets on startup (shell/ash.c, init()).
    private static let shellOwnedVariables = ["IFS", "OPTIND", "PPID", "SHLVL"]

    func readExitCode() -> Int32? {
        guard let raw = try? String(contentsOf: exitCodeFile, encoding: .utf8),
              let code = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        return code
    }
}

/// POSIX single-quote escaping; safe for every byte sequence except NUL,
/// which cannot occur in a C environment variable anyway.
func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
