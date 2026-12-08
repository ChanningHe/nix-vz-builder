#import "ControlDir.h"

static NSString *const OutputNameCharacters = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+-._?=";

static NSComparisonResult CompareCodePoints(NSString *a, NSString *b) {
    NSData *x = [a dataUsingEncoding:NSUTF8StringEncoding], *y = [b dataUsingEncoding:NSUTF8StringEncoding];
    int order = memcmp(x.bytes, y.bytes, MIN(x.length, y.length));
    if (order) return order < 0 ? NSOrderedAscending : NSOrderedDescending;
    if (x.length == y.length) return NSOrderedSame;
    return x.length < y.length ? NSOrderedAscending : NSOrderedDescending;
}

NSArray<NSString *> *NVBSortedByCodePoint(NSArray<NSString *> *strings) {
    return [strings sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return CompareCodePoints(a, b);
    }];
}

/// Double-quoted, with backslash, quote and control characters escaped,
/// so a rejected value is visible in a one-line error.
static NSString *Quoted(NSString *s) {
    NSMutableString *quoted = [NSMutableString stringWithString:@"\""];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '"' || c == '\\') {
            [quoted appendFormat:@"\\%C", c];
        } else if (c == '\n') {
            [quoted appendString:@"\\n"];
        } else if (c == '\r') {
            [quoted appendString:@"\\r"];
        } else if (c == '\t') {
            [quoted appendString:@"\\t"];
        } else if (c < 0x20 || c == 0x7F) {
            [quoted appendFormat:@"\\u{%02X}", c];
        } else {
            [quoted appendString:[NSString stringWithCharacters:&c length:1]];
        }
    }
    [quoted appendString:@"\""];
    return quoted;
}

static BOOL ContainsUnit(NSString *s, unichar unit) {
    for (NSUInteger i = 0; i < s.length; i++) {
        if ([s characterAtIndex:i] == unit) return YES;
    }
    return NO;
}

/// POSIX single-quote escaping. The search must be literal: NSString's
/// default comparison skips a quote that a combining mark follows.
static NSString *ShellQuote(NSString *s) {
    NSString *escaped = [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"
                                                        options:NSLiteralSearch range:NSMakeRange(0, s.length)];
    return [NSString stringWithFormat:@"'%@'", escaped];
}

static NSError *Wrapped(NSError *error) {
    return NVBError(error.description);
}

static BOOL WriteData(NSData *data, NSURL *url, NSError **error) {
    NSError *underlying = nil;
    if ([data writeToURL:url options:0 error:&underlying]) return YES;
    *error = Wrapped(underlying);
    return NO;
}

static BOOL CreateSparseFile(NSURL *url, NSInteger size, NSError **error) {
    if (![NSFileManager.defaultManager createFileAtPath:url.path contents:nil attributes:@{NSFilePosixPermissions: @0600}]) {
        *error = NVBError([@"cannot create scratch image " stringByAppendingString:url.path]);
        return NO;
    }
    NSError *underlying = nil;
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:url error:&underlying];
    BOOL ok = handle && [handle truncateAtOffset:(unsigned long long)size error:&underlying];
    [handle closeAndReturnError:nil];
    if (!ok) *error = Wrapped(underlying);
    return ok;
}

/// The exec script run by the guest init via `/bin/sh`. All quoting is
/// done here so the guest needs no JSON parser — busybox sh is enough.
///
/// Env var names are validated, not just quoted: shell quoting protects
/// the shell, but `env NAME=VALUE` still parses its own argv, so a name
/// beginning with '-' would be read as an env(1) flag (build abort) and
/// a name containing '=' would mis-split. Such names never occur in real
/// derivations; reject them rather than emit a broken script. A NUL in a
/// value cannot be passed through a C environment at all.
///
/// NIX_BUILD_CORES is capped at the vCPU count: Nix sets it from the
/// host's cores, and that many jobs in a guest with fewer vCPUs and fixed
/// memory end in OOM kills. Nix's 0 means "all cores".
///
/// Nix runs the builder with argv[0] set to its base name, which GNU
/// env's -a does too. Nothing may stand between env and the builder: a
/// shell would add variables and run a builder the kernel refuses
/// (ENOEXEC) as a script, where Nix fails the build.
static NSString *_Nullable RunScript(NVBBuildRequest *request, NSInteger cpus, NSError **error) {
    for (NSString *key in NVBSortedByCodePoint(request.env.allKeys)) {
        if (key.length == 0 || [key hasPrefix:@"-"] || ContainsUnit(key, '=') || ContainsUnit(key, '\n') || ContainsUnit(key, 0)) {
            *error = NVBError([@"invalid environment variable name: " stringByAppendingString:Quoted(key)]);
            return nil;
        }
        if (ContainsUnit(request.env[key], 0)) {
            *error = NVBError([NSString stringWithFormat:@"environment variable %@ contains a NUL character, which an environment cannot carry", Quoted(key)]);
            return nil;
        }
    }
    for (NSString *argument in [@[request.builder] arrayByAddingObjectsFromArray:request.args]) {
        if (ContainsUnit(argument, 0)) {
            *error = NVBError(@"the builder or one of its arguments contains a NUL character, which a command line cannot carry");
            return nil;
        }
    }
    // env(1) takes a leading argument with '=' as an assignment, not as the
    // command, and would run the builder's first argument instead.
    if (ContainsUnit(request.builder, '=')) {
        *error = NVBError([NSString stringWithFormat:@"builder path %@ contains \"=\", which env(1) cannot run as a command", Quoted(request.builder)]);
        return nil;
    }
    NSMutableDictionary<NSString *, NSString *> *environment = [request.env mutableCopy];
    NSString *cores = environment[@"NIX_BUILD_CORES"];
    if (cores) {
        BOOL negative;
        uint64_t magnitude;
        int64_t requested = NVBParseInteger(cores, &negative, &magnitude) && !negative && magnitude <= INT64_MAX ? (int64_t)magnitude : 0;
        environment[@"NIX_BUILD_CORES"] = [NSString stringWithFormat:@"%lld", requested > 0 ? MIN(requested, (int64_t)cpus) : (int64_t)cpus];
    }
    NSMutableArray<NSString *> *assignments = [NSMutableArray array];
    for (NSString *key in NVBSortedByCodePoint(environment.allKeys)) {
        [assignments addObject:ShellQuote([NSString stringWithFormat:@"%@=%@", key, environment[key]])];
    }
    NSString *argv0 = request.builder;
    for (NSString *component in [request.builder componentsSeparatedByString:@"/"]) {
        if (component.length) argv0 = component;
    }
    NSMutableArray<NSString *> *argv = [NSMutableArray arrayWithObject:ShellQuote(request.builder)];
    for (NSString *arg in request.args) [argv addObject:ShellQuote(arg)];
    return [NSString stringWithFormat:@"#!/bin/sh\n"
                                      @"cd %@ || { echo \"nvb: cannot enter build dir\" >&2; exit 125; }\n"
                                      @"exec /bin/env -i -a %@ \\\n"
                                      @"  %@ \\\n"
                                      @"  %@",
                                      ShellQuote(request.tmpDirInSandbox), ShellQuote(argv0),
                                      [assignments componentsJoinedByString:@" \\\n  "],
                                      [argv componentsJoinedByString:@" "]];
}

/// The guest (as root) copies each output by its base name from the
/// overlay's upper layer into the host store, so every entry must be a
/// plain store path name directly under the store dir: no '/', no '.'
/// or '..', no newline that would split a line.
static NSString *_Nullable OutputList(NVBBuildRequest *request, NSError **error) {
    NSString *prefix = [request.storeDir stringByAppendingString:@"/"];
    NSCharacterSet *disallowed = [NSCharacterSet characterSetWithCharactersInString:OutputNameCharacters].invertedSet;
    NSMutableString *list = [NSMutableString string];
    for (NSString *outputPath in NVBSortedByCodePoint(request.outputs.allValues)) {
        NSString *name = [outputPath hasPrefix:prefix] ? [outputPath substringFromIndex:prefix.length] : @"";
        if (!name.length || [name hasPrefix:@"."] || [name rangeOfCharacterFromSet:disallowed].location != NSNotFound) {
            *error = NVBError([@"unexpected output path: " stringByAppendingString:Quoted(outputPath)]);
            return nil;
        }
        [list appendFormat:@"%@\n", outputPath];
    }
    return list;
}

@implementation NVBControlDir

- (instancetype)initWithPath:(NSURL *)path {
    if ((self = [super init])) _path = path;
    return self;
}

- (NSURL *)file:(NSString *)name {
    return [self.path URLByAppendingPathComponent:name];
}

- (NSURL *)scratchImage {
    return [self file:@"scratch.img"];
}

+ (instancetype)createForRequest:(NVBBuildRequest *)request options:(NVBOptions *)options
                         network:(BOOL)network debug:(NVBDebugLog)debug error:(NSError **)error {
    NSURL *dir = [NVBFileURL(request.topTmpDir) URLByAppendingPathComponent:@".nvb"];
    NSError *underlying = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:&underlying]) {
        *error = Wrapped(underlying);
        return nil;
    }
    NVBControlDir *control = [[self alloc] initWithPath:dir];
    // Clear stale state so the guest's crash-loop guard starts fresh and
    // we can never read a previous run's exit code.
    [NSFileManager.defaultManager removeItemAtURL:[control file:@"exit-code"] error:nil];
    [NSFileManager.defaultManager removeItemAtURL:[control file:@"started"] error:nil];
    NSString *script = RunScript(request, options.cpus, error);
    if (!script || !WriteData([script dataUsingEncoding:NSUTF8StringEncoding], [control file:@"run.sh"], error)) return nil;
    NSString *outputs = OutputList(request, error);
    if (!outputs || !WriteData([outputs dataUsingEncoding:NSUTF8StringEncoding], [control file:@"outputs"], error)) return nil;
    if (!CreateSparseFile(control.scratchImage, options.scratchBytes, error)) return nil;
    if (network && ![control stageNetworkFilesWithDebug:debug error:error]) return nil;
    return control;
}

/// Nix's sandbox gives fixed-output builds the CA bundle it was
/// configured with (NIX_SSL_CERT_FILE, else the standard path) and the
/// host's /etc/services; fetchers that do not bring their own need them.
- (BOOL)stageNetworkFilesWithDebug:(NVBDebugLog)debug error:(NSError **)error {
    NSMutableArray<NSString *> *caCandidates = [NSMutableArray array];
    NSString *configured = NSProcessInfo.processInfo.environment[@"NIX_SSL_CERT_FILE"];
    if (configured) [caCandidates addObject:configured];
    [caCandidates addObject:@"/etc/ssl/certs/ca-certificates.crt"];
    return [self stage:caCandidates as:[self file:@"ca-certificates.crt"] debug:debug error:error]
        && [self stage:@[@"/etc/services"] as:[self file:@"services"] debug:debug error:error];
}

/// Copies the first readable candidate's content, following symlinks:
/// a link to a host path would dangle in the guest.
- (BOOL)stage:(NSArray<NSString *> *)candidates as:(NSURL *)target debug:(NVBDebugLog)debug error:(NSError **)error {
    for (NSString *candidate in candidates) {
        NSData *data = [NSData dataWithContentsOfURL:NVBFileURL(candidate) options:0 error:nil];
        if (data) return WriteData(data, target, error);
    }
    NSMutableArray<NSString *> *quoted = [NSMutableArray array];
    for (NSString *candidate in candidates) [quoted addObject:Quoted(candidate)];
    debug([NSString stringWithFormat:@"none of [%@] is readable; the build gets no %@",
                                     [quoted componentsJoinedByString:@", "], target.lastPathComponent]);
    return YES;
}

- (BOOL)readExitCode:(int32_t *)code {
    NSString *raw = [NSString stringWithContentsOfURL:[self file:@"exit-code"] encoding:NSUTF8StringEncoding error:nil];
    BOOL negative;
    uint64_t magnitude;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed || !NVBParseInteger(trimmed, &negative, &magnitude) || magnitude > (negative ? 1ULL << 31 : (uint64_t)INT32_MAX)) return NO;
    *code = negative ? (int32_t)(0 - (int64_t)magnitude) : (int32_t)magnitude;
    return YES;
}

@end
