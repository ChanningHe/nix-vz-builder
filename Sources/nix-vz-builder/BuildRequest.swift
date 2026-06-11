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

    /// Fixed-output derivations (fetchers) are the only builds that get a
    /// network device: their output is verified by hash, matching the trust
    /// model of Nix's own sandbox, which also allows FODs network access.
    func isFixedOutput(debug: (String) -> Void = { _ in }) -> Bool {
        if env["outputHash"] != nil { return true }
        // structuredAttrs derivations keep their attrs in .attrs.json inside
        // the build dir instead of the environment. The env var is
        // attacker-controlled, so confine the read to the build dir, require
        // a regular file, and cap its size — never let a crafted path turn
        // the host process into an arbitrary-read / OOM oracle.
        guard let attrsFile = env["NIX_ATTRS_JSON_FILE"],
              attrsFile.hasPrefix(tmpDirInSandbox + "/") else { return false }
        let hostPath = tmpDir + attrsFile.dropFirst(tmpDirInSandbox.count)
        let resolved = URL(fileURLWithPath: hostPath).standardizedFileURL.resolvingSymlinksInPath()
        let buildDir = URL(fileURLWithPath: tmpDir).standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(buildDir.path + "/") else {
            debug("ignoring NIX_ATTRS_JSON_FILE outside build dir: \(hostPath)")
            return false
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? Int, size < 16 << 20 else {
            debug("ignoring non-regular or oversized .attrs.json: \(resolved.path)")
            return false
        }
        guard let data = try? Data(contentsOf: resolved),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            debug("could not parse .attrs.json: \(resolved.path)")
            return false
        }
        return json["outputHash"] != nil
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
        // The guest hardcodes this layout (binds topTmpDir/build to /build).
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
