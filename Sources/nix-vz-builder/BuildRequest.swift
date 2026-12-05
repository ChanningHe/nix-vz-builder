import Foundation

/// The build environment description Nix passes to an external builder.
/// Protocol documented in the Nix manual under the `external-builders`
/// setting; this is `"version": 1`.
struct BuildRequest: Decodable {
    let version: Int
    let system: String
    let builder: String
    let args: [String]
    let env: [String: String]
    let inputPaths: [String]
    let outputs: [String: String]
    let storeDir: String
    let realStoreDir: String
    let tmpDir: String
    let tmpDirInSandbox: String
    let topTmpDir: String

    static let supportedVersion = 1

    /// The derivation's attributes from `.attrs.json` for `__structuredAttrs`
    /// derivations, nil otherwise or when the file is unusable.
    ///
    /// The NIX_ATTRS_JSON_FILE env var is attacker-controlled, so confine the
    /// read to the build dir, require a regular file, and cap its size —
    /// never let a crafted path turn the host process into an arbitrary-read
    /// / OOM oracle.
    func structuredAttrs(debug: (String) -> Void = { _ in }) -> [String: Any]? {
        guard let attrsFile = env["NIX_ATTRS_JSON_FILE"],
              attrsFile.hasPrefix(tmpDirInSandbox + "/") else { return nil }
        let hostPath = tmpDir + attrsFile.dropFirst(tmpDirInSandbox.count)
        let resolved = URL(fileURLWithPath: hostPath).standardizedFileURL.resolvingSymlinksInPath()
        let buildDir = URL(fileURLWithPath: tmpDir).standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(buildDir.path + "/") else {
            debug("ignoring NIX_ATTRS_JSON_FILE outside build dir: \(hostPath)")
            return nil
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, size < 16 << 20 else {
            debug("ignoring non-regular or oversized .attrs.json: \(resolved.path)")
            return nil
        }
        guard let data = try? Data(contentsOf: resolved),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            debug("could not parse .attrs.json: \(resolved.path)")
            return nil
        }
        return json
    }

    /// Fixed-output derivations (fetchers) are the only builds that get a
    /// network device: their output is verified by hash, matching the trust
    /// model of Nix's own sandbox, which also allows FODs network access.
    func isFixedOutput(structuredAttrs attrs: [String: Any]?) -> Bool {
        env["outputHash"] != nil || attrs?["outputHash"] != nil
    }

    /// Nix matches required features against the machine's own
    /// `system-features`, not against the external builder, so a derivation
    /// needing something the VM lacks (e.g. kvm) can still reach us.
    /// Non-structured derivations carry the list space-separated in env.
    func requiredSystemFeatures(structuredAttrs attrs: [String: Any]?) -> Set<String> {
        let fromEnv = (env["requiredSystemFeatures"] ?? "")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let fromAttrs = attrs?["requiredSystemFeatures"] as? [String] ?? []
        return Set(fromEnv + fromAttrs)
    }

    static func load(from path: String) throws -> BuildRequest {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw NVBError("cannot read build request \(path): \(error.localizedDescription)")
        }
        let request: BuildRequest
        do {
            request = try JSONDecoder().decode(BuildRequest.self, from: data)
        } catch {
            throw NVBError("cannot parse build request \(path): \(error)")
        }
        guard request.version == supportedVersion else {
            throw NVBError("unsupported build request version \(request.version), expected \(supportedVersion)")
        }
        // The guest hardcodes this layout (copies topTmpDir/build to /build).
        // Fail loudly if a future Nix changes it, rather than booting a VM
        // that fails opaquely.
        guard request.tmpDir == request.topTmpDir + "/build" else {
            throw NVBError("unexpected build-dir layout: tmpDir=\(request.tmpDir) topTmpDir=\(request.topTmpDir)")
        }
        return request
    }
}

struct NVBError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}
