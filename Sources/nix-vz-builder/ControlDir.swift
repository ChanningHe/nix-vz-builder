import Foundation

/// The control directory `<topTmpDir>/.nvb/` shared with the guest via the
/// "nvb-top" virtiofs share. The host writes `run.sh`; the guest writes
/// `exit-code` just before powering off.
struct ControlDir {
    let path: URL

    var runScript: URL { path.appendingPathComponent("run.sh") }
    var exitCodeFile: URL { path.appendingPathComponent("exit-code") }
    var startedFile: URL { path.appendingPathComponent("started") }

    static func create(for request: BuildRequest) throws -> ControlDir {
        let dir = URL(fileURLWithPath: request.topTmpDir).appendingPathComponent(".nvb")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let control = ControlDir(path: dir)
        // Clear stale state so the guest's crash-loop guard starts fresh and
        // we can never read a previous run's exit code.
        try? FileManager.default.removeItem(at: control.exitCodeFile)
        try? FileManager.default.removeItem(at: control.startedFile)
        let script = try makeRunScript(for: request)
        try script.data(using: .utf8)!.write(to: control.runScript)
        return control
    }

    /// The exec script run by the guest init via `/bin/sh`. All quoting is
    /// done here so the guest needs no JSON parser — busybox sh is enough.
    ///
    /// Env var names are validated, not just quoted: shell quoting protects
    /// the shell, but `env NAME=VALUE` still parses its own argv, so a name
    /// beginning with '-' would be read as an env(1) flag (build abort) and
    /// a name containing '=' would mis-split. Such names never occur in real
    /// derivations; reject them rather than emit a broken script.
    static func makeRunScript(for request: BuildRequest) throws -> String {
        for key in request.env.keys {
            guard !key.isEmpty, key.first != "-",
                  !key.contains("="), !key.contains("\n"), !key.contains("\0") else {
                throw NVBError("invalid environment variable name: \(key.debugDescription)")
            }
        }
        let env = request.env
            .sorted { $0.key < $1.key }
            .map { shellQuote("\($0.key)=\($0.value)") }
            .joined(separator: " \\\n  ")
        let argv = ([request.builder] + request.args)
            .map(shellQuote)
            .joined(separator: " ")
        return """
        #!/bin/sh
        cd \(shellQuote(request.tmpDirInSandbox)) || { echo "nvb: cannot enter build dir" >&2; exit 125; }
        exec /bin/env -i \\
          \(env) \\
          \(argv)
        """
    }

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
