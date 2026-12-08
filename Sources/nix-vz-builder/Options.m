#import "Options.h"
#import "Common.h"
#import <Virtualization/Virtualization.h>

static const NSInteger DefaultCPUs = 4;
static const uint64_t DefaultMemoryBytes = 8ULL << 30;
static const NSInteger DefaultScratchBytes = 32LL << 30;
// The scratch image is a disk image (whole 512-byte sectors) and holds
// /build plus the new outputs; below this even trivial builds fail in
// ways that do not point at the limit.
static const NSInteger ScratchGranularity = 1 << 20;
static const NSInteger MinimumScratchBytes = 64 << 20;

@implementation NVBOptions

- (instancetype)initWithGuestDir:(NSString *)guestDir cpus:(NSInteger)cpus memoryBytes:(uint64_t)memoryBytes
                    scratchBytes:(NSInteger)scratchBytes debug:(BOOL)debug buildRequestPath:(NSString *)path {
    if ((self = [super init])) {
        _guestDir = [guestDir copy];
        _cpus = cpus;
        _memoryBytes = memoryBytes;
        _scratchBytes = scratchBytes;
        _debug = debug;
        _buildRequestPath = [path copy];
    }
    return self;
}

static BOOL PositiveInt(NSString *_Nullable s, NSInteger *value) {
    BOOL negative;
    uint64_t n;
    if (!s || !NVBParseInteger(s, &negative, &n) || negative || n == 0 || n > (uint64_t)NSIntegerMax) return NO;
    *value = (NSInteger)n;
    return YES;
}

static BOOL PositiveUInt64(NSString *_Nullable s, uint64_t *value) {
    BOOL negative;
    uint64_t n;
    if (!s || !NVBParseInteger(s, &negative, &n) || negative || n == 0) return NO;
    *value = n;
    return YES;
}

static NSError *InvalidEnv(NSString *key, NSString *raw) {
    return NVBError([NSString stringWithFormat:@"%@ is not a valid value: %@", key, raw]);
}

/// Rounds up to whole MiB and enforces the minimum.
static BOOL RoundScratch(NSInteger requested, NSInteger *rounded, NSError **error) {
    if (requested < MinimumScratchBytes) {
        *error = NVBError([NSString stringWithFormat:@"--scratch-bytes (nix-darwin: scratchBytes) must be at least %ld (64 MiB), got %ld",
                                                     (long)MinimumScratchBytes, (long)requested]);
        return NO;
    }
    if (requested > NSIntegerMax - (ScratchGranularity - 1)) {
        *error = NVBError([NSString stringWithFormat:@"--scratch-bytes is too large: %ld", (long)requested]);
        return NO;
    }
    *rounded = (requested + ScratchGranularity - 1) / ScratchGranularity * ScratchGranularity;
    return YES;
}

static NSInteger ClampCPUs(NSInteger requested) {
    NSInteger lower = (NSInteger)VZVirtualMachineConfiguration.minimumAllowedCPUCount;
    NSInteger upper = (NSInteger)VZVirtualMachineConfiguration.maximumAllowedCPUCount;
    return MIN(MAX(requested, lower), upper);
}

static uint64_t ClampMemory(uint64_t requested) {
    return MIN(MAX(requested, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
               VZVirtualMachineConfiguration.maximumAllowedMemorySize);
}

+ (instancetype)parseArguments:(NSArray<NSString *> *)arguments error:(NSError **)error {
    NSDictionary<NSString *, NSString *> *environment = NSProcessInfo.processInfo.environment;
    NSString *guestDir = environment[@"NVB_GUEST_DIR"];
    NSInteger cpus = DefaultCPUs;
    uint64_t memoryBytes = DefaultMemoryBytes;
    NSInteger scratchBytes = DefaultScratchBytes;
    NSString *raw;
    if ((raw = environment[@"NVB_CPUS"]) && !PositiveInt(raw, &cpus)) {
        *error = InvalidEnv(@"NVB_CPUS", raw);
        return nil;
    }
    if ((raw = environment[@"NVB_MEMORY_BYTES"]) && !PositiveUInt64(raw, &memoryBytes)) {
        *error = InvalidEnv(@"NVB_MEMORY_BYTES", raw);
        return nil;
    }
    if ((raw = environment[@"NVB_SCRATCH_BYTES"]) && !PositiveInt(raw, &scratchBytes)) {
        *error = InvalidEnv(@"NVB_SCRATCH_BYTES", raw);
        return nil;
    }
    BOOL debug = [environment[@"NVB_DEBUG"] isEqualToString:@"1"];

    NSString *requestPath = nil;
    NSEnumerator<NSString *> *iterator = arguments.objectEnumerator;
    NSString *arg;
    while ((arg = iterator.nextObject)) {
        if ([arg isEqualToString:@"--guest-dir"]) {
            if (!(guestDir = iterator.nextObject)) {
                *error = NVBError(@"--guest-dir requires a value");
                return nil;
            }
        } else if ([arg isEqualToString:@"--cpus"]) {
            if (!PositiveInt(iterator.nextObject, &cpus)) {
                *error = NVBError(@"--cpus requires a positive integer");
                return nil;
            }
        } else if ([arg isEqualToString:@"--memory-bytes"]) {
            if (!PositiveUInt64(iterator.nextObject, &memoryBytes)) {
                *error = NVBError(@"--memory-bytes requires a positive integer");
                return nil;
            }
        } else if ([arg isEqualToString:@"--scratch-bytes"]) {
            if (!PositiveInt(iterator.nextObject, &scratchBytes)) {
                *error = NVBError(@"--scratch-bytes requires a positive integer");
                return nil;
            }
        } else if ([arg isEqualToString:@"--debug"]) {
            debug = YES;
        } else if ([arg hasPrefix:@"-"]) {
            *error = NVBError([@"unknown flag " stringByAppendingString:arg]);
            return nil;
        } else {
            // Nix appends the build.json path as the final argument.
            requestPath = arg;
        }
    }

    if (!requestPath) {
        *error = NVBError(@"usage: nix-vz-builder [--guest-dir DIR] [--cpus N] [--memory-bytes N] [--scratch-bytes N] [--debug] <build.json>");
        return nil;
    }
    if (!guestDir) {
        *error = NVBError(@"no guest directory: pass --guest-dir or set NVB_GUEST_DIR");
        return nil;
    }
    NSInteger rounded;
    if (!RoundScratch(scratchBytes, &rounded, error)) return nil;
    return [[self alloc] initWithGuestDir:guestDir cpus:ClampCPUs(cpus) memoryBytes:ClampMemory(memoryBytes)
                             scratchBytes:rounded debug:debug buildRequestPath:requestPath];
}

- (NSURL *)kernelURL {
    return [NVBFileURL(self.guestDir) URLByAppendingPathComponent:@"Image"];
}

- (NSURL *)initramfsURL {
    return [NVBFileURL(self.guestDir) URLByAppendingPathComponent:@"initramfs.cpio.gz"];
}

@end
