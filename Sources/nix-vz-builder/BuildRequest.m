#import "BuildRequest.h"
#import "JSON.h"

static const NSInteger SupportedVersion = 1;
static const unsigned long long MaximumAttrsBytes = 16 << 20;

// build.json is untrusted input: every field is type-checked before use,
// and a wrong type is reported, never trusted.

static BOOL IsBool(id value) {
    return CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL IsStringArray(id value) {
    if (![value isKindOfClass:NSArray.class]) return NO;
    for (id element in value) {
        if (![element isKindOfClass:NSString.class]) return NO;
    }
    return YES;
}

static BOOL IsStringDictionary(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    for (id element in [value allValues]) {
        if (![element isKindOfClass:NSString.class]) return NO;
    }
    return YES;
}

/// The Unicode White_Space characters, which separate the
/// requiredSystemFeatures list (NSCharacterSet.whitespaceCharacterSet also
/// contains zero-width characters such as U+200B).
static NSCharacterSet *WhiteSpace(void) {
    static const NSRange ranges[] = {{0x09, 5}, {0x20, 1}, {0x85, 1}, {0xA0, 1}, {0x1680, 1}, {0x2000, 11},
                                     {0x2028, 2}, {0x202F, 1}, {0x205F, 1}, {0x3000, 1}};
    NSMutableCharacterSet *set = [NSMutableCharacterSet new];
    for (size_t i = 0; i < sizeof ranges / sizeof ranges[0]; i++) [set addCharactersInRange:ranges[i]];
    return set;
}

@implementation NVBBuildRequest

/// Nil with *problem set when a field is missing or has the wrong type.
- (nullable instancetype)initWithJSON:(NSDictionary *)json problem:(NSString **)problem {
    if (!(self = [super init])) return nil;
    NSString *_Nullable (^check)(NSString *, BOOL (^)(id), NSString *) = ^NSString *(NSString *key, BOOL (^valid)(id), NSString *expected) {
        id value = json[key];
        if (!value) return [NSString stringWithFormat:@"missing field \"%@\"", key];
        return valid(value) ? nil : [NSString stringWithFormat:@"field \"%@\" is not %@", key, expected];
    };
    BOOL (^isString)(id) = ^BOOL(id v) { return [v isKindOfClass:NSString.class]; };
    BOOL (^isInteger)(id) = ^BOOL(id v) {
        return [v isKindOfClass:NSNumber.class] && !IsBool(v) && strcmp([v objCType], @encode(long long)) == 0;
    };
    BOOL (^isStringArray)(id) = ^BOOL(id v) { return IsStringArray(v); };
    BOOL (^isStringDictionary)(id) = ^BOOL(id v) { return IsStringDictionary(v); };
    NSArray *fields = @[
        @[@"version", isInteger, @"an integer"],
        @[@"system", isString, @"a string"],
        @[@"builder", isString, @"a string"],
        @[@"args", isStringArray, @"an array of strings"],
        @[@"env", isStringDictionary, @"an object with string values"],
        @[@"inputPaths", isStringArray, @"an array of strings"],
        @[@"outputs", isStringDictionary, @"an object with string values"],
        @[@"storeDir", isString, @"a string"],
        @[@"realStoreDir", isString, @"a string"],
        @[@"tmpDir", isString, @"a string"],
        @[@"tmpDirInSandbox", isString, @"a string"],
        @[@"topTmpDir", isString, @"a string"],
    ];
    for (NSArray *field in fields) {
        if ((*problem = check(field[0], field[1], field[2]))) return nil;
    }
    _version = [json[@"version"] integerValue];
    _system = json[@"system"];
    _builder = json[@"builder"];
    _args = json[@"args"];
    _env = json[@"env"];
    _inputPaths = json[@"inputPaths"];
    _outputs = json[@"outputs"];
    _storeDir = json[@"storeDir"];
    _realStoreDir = json[@"realStoreDir"];
    _tmpDir = json[@"tmpDir"];
    _tmpDirInSandbox = json[@"tmpDirInSandbox"];
    _topTmpDir = json[@"topTmpDir"];
    return self;
}

+ (instancetype)loadFromPath:(NSString *)path error:(NSError **)error {
    NSError *underlying = nil;
    NSData *data = [NSData dataWithContentsOfURL:NVBFileURL(path) options:0 error:&underlying];
    if (!data) {
        *error = NVBError([NSString stringWithFormat:@"cannot read build request %@: %@", path, underlying.localizedDescription]);
        return nil;
    }
    NSString *problem = nil;
    id json = NVBParseJSON(data, &problem);
    NVBBuildRequest *request = nil;
    if (!json) {
        problem = [@"invalid JSON: " stringByAppendingString:problem];
    } else if (![json isKindOfClass:NSDictionary.class]) {
        problem = @"the top-level value is not an object";
    } else {
        request = [[self alloc] initWithJSON:json problem:&problem];
    }
    if (!request) {
        *error = NVBError([NSString stringWithFormat:@"cannot parse build request %@: %@", path, problem]);
        return nil;
    }
    if (request.version != SupportedVersion) {
        *error = NVBError([NSString stringWithFormat:@"unsupported build request version %ld, expected %ld",
                                                     (long)request.version, (long)SupportedVersion]);
        return nil;
    }
    // A path with a NUL names no file, and Foundation raises an exception
    // on one instead of returning an error.
    for (NSString *directory in @[request.storeDir, request.realStoreDir, request.tmpDir, request.tmpDirInSandbox, request.topTmpDir]) {
        if ([directory rangeOfString:@"\0" options:NSLiteralSearch].location != NSNotFound) {
            *error = NVBError(@"a directory in the build request contains a NUL character");
            return nil;
        }
    }
    // The guest hardcodes this layout (copies topTmpDir/build to /build).
    // Fail loudly if a future Nix changes it, rather than booting a VM
    // that fails opaquely.
    if (![request.tmpDir isEqualToString:[request.topTmpDir stringByAppendingString:@"/build"]]) {
        *error = NVBError([NSString stringWithFormat:@"unexpected build-dir layout: tmpDir=%@ topTmpDir=%@",
                                                     request.tmpDir, request.topTmpDir]);
        return nil;
    }
    return request;
}

// The NIX_ATTRS_JSON_FILE env var is attacker-controlled, so confine the
// read to the build dir, require a regular file, and cap its size — never
// let a crafted path turn the host process into an arbitrary-read / OOM
// oracle.
- (NSDictionary<NSString *, id> *)structuredAttrsWithDebug:(NVBDebugLog)debug {
    NSString *attrsFile = self.env[@"NIX_ATTRS_JSON_FILE"];
    if (![attrsFile hasPrefix:[self.tmpDirInSandbox stringByAppendingString:@"/"]]) return nil;
    NSString *hostPath = [self.tmpDir stringByAppendingString:[attrsFile substringFromIndex:self.tmpDirInSandbox.length]];
    NSURL *resolved = NVBFileURL(hostPath).URLByStandardizingPath.URLByResolvingSymlinksInPath;
    NSURL *buildDir = NVBFileURL(self.tmpDir).URLByStandardizingPath.URLByResolvingSymlinksInPath;
    if (![resolved.path hasPrefix:[buildDir.path stringByAppendingString:@"/"]]) {
        debug([@"ignoring NIX_ATTRS_JSON_FILE outside build dir: " stringByAppendingString:hostPath]);
        return nil;
    }
    NSDictionary<NSFileAttributeKey, id> *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:resolved.path error:nil];
    if (![attributes.fileType isEqualToString:NSFileTypeRegular] || attributes.fileSize >= MaximumAttrsBytes) {
        debug([@"ignoring non-regular or oversized .attrs.json: " stringByAppendingString:resolved.path]);
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:resolved options:0 error:nil];
    NSString *problem = nil;
    id json = data ? NVBParseJSON(data, &problem) : nil;
    if (![json isKindOfClass:NSDictionary.class]) {
        debug([@"could not parse .attrs.json: " stringByAppendingString:resolved.path]);
        return nil;
    }
    return json;
}

- (BOOL)isFixedOutputWithAttrs:(NSDictionary<NSString *, id> *)attrs {
    return self.env[@"outputHash"] != nil || attrs[@"outputHash"] != nil;
}

- (NSSet<NSString *> *)requiredSystemFeaturesWithAttrs:(NSDictionary<NSString *, id> *)attrs {
    NSString *fromEnv = self.env[@"requiredSystemFeatures"] ?: @"";
    NSMutableSet<NSString *> *features = [NSMutableSet setWithArray:
        [fromEnv componentsSeparatedByCharactersInSet:WhiteSpace()]];
    [features removeObject:@""];
    id fromAttrs = attrs[@"requiredSystemFeatures"];
    if (IsStringArray(fromAttrs)) [features addObjectsFromArray:fromAttrs];
    return features;
}

@end
