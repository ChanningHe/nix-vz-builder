// nix-vz-builder: an external builder (`external-builders` experimental
// feature) that realises Linux derivations on macOS inside an ephemeral
// Virtualization.framework VM.

#import <Foundation/Foundation.h>
#include <unistd.h>
#import "BuildRequest.h"
#import "ControlDir.h"
#import "Options.h"
#import "VM.h"

static int Fail(NSError *error) {
    NVBLog([@"error: " stringByAppendingString:error.localizedDescription]);
    return 1;
}

static int Run(NSArray<NSString *> *arguments) {
    // The store-integrity model depends on virtiofs ops running as the
    // unprivileged build user: the guest's root maps to our euid on the
    // host store. As root, a malicious guest could overwrite any registered
    // path. Refuse rather than silently weaken the boundary.
    if (geteuid() == 0) {
        NVBLog(@"error: refusing to run as root; external builders must run as an unprivileged build user");
        return 1;
    }
    NSError *error = nil;
    NVBOptions *options = [NVBOptions parseArguments:arguments error:&error];
    if (!options) return Fail(error);
    NVBBuildRequest *request = [NVBBuildRequest loadFromPath:options.buildRequestPath error:&error];
    if (!request) return Fail(error);
    NVBDebugLog debug = ^(NSString *message) {
        if (options.debug) NVBLog(message);
    };
    NSDictionary<NSString *, id> *attrs = [request structuredAttrsWithDebug:debug];
    // Without /dev/kvm, qemu silently falls back to TCG and a NixOS test
    // crawls for hours instead of failing.
    if ([[request requiredSystemFeaturesWithAttrs:attrs] containsObject:@"kvm"]) {
        return Fail(NVBError(@"derivation requires system feature 'kvm', which this builder does not provide (no nested virtualization in the build VM)"));
    }
    BOOL network = [request isFixedOutputWithAttrs:attrs];
    NVBControlDir *control = [NVBControlDir createForRequest:request options:options network:network debug:debug error:&error];
    if (!control) return Fail(error);
    NVBConsoleRelay *console = [NVBConsoleRelay new];
    VZVirtualMachineConfiguration *configuration = NVBMakeConfiguration(request, options, control, network, console, &error);
    if (!configuration) return Fail(error);
    [console start];

    // Handshake: tell Nix the build environment is ready. Everything after
    // this byte is the build log.
    const uint8_t handshake[] = {0x02, 0x0A};
    [NSFileHandle.fileHandleWithStandardOutput writeData:[NSData dataWithBytes:handshake length:sizeof handshake]];

    if (options.debug) {
        NVBLog([NSString stringWithFormat:@"starting %@ VM (cpus=%ld, memory=%llu, network=%@) for %@",
                                          request.system, (long)options.cpus, options.memoryBytes,
                                          network ? @"true" : @"false",
                                          NVBSortedByCodePoint(request.outputs.allValues).firstObject ?: @"?"]);
    }

    NVBVMRunner *runner = [[NVBVMRunner alloc] initWithConfiguration:configuration];
    BOOL stopped = [runner run:&error];
    // Every path below flushes buffered guest output last, including on
    // VMM-level failure, where the tail usually explains the cause.
    if (!stopped) {
        [console finish];
        return Fail(error);
    }
    int32_t exitCode;
    if (![control readExitCode:&exitCode]) {
        NVBLog(@"guest stopped without reporting an exit code (boot or mount failure?); rerun with --debug (nix-darwin: programs.nix-vz-builder.debug = true) for the guest console");
        [console finish];
        return 1;
    }
    if (exitCode != 0) {
        NVBLog([NSString stringWithFormat:@"builder failed with exit code %d", exitCode]);
        [console finish];
        return exitCode >= 1 && exitCode <= 255 ? exitCode : 1;
    }
    [console finish];
    return 0;
}

int main(void) {
    @autoreleasepool {
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        return Run([arguments subarrayWithRange:NSMakeRange(1, arguments.count - 1)]);
    }
}
