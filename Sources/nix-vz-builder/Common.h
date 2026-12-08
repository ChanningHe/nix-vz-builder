#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^NVBDebugLog)(NSString *message);

/// Writes "nix-vz-builder: <message>" to stderr.
static inline void NVBLog(NSString *message) {
    NSString *line = [NSString stringWithFormat:@"nix-vz-builder: %@\n", message];
    [NSFileHandle.fileHandleWithStandardError writeData:[line dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES]];
}

/// An error whose localizedDescription is the message printed after
/// "error: ".
static inline NSError *NVBError(NSString *message) {
    return [NSError errorWithDomain:@"nix-vz-builder" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// A file URL for any path string; NSURL returns nil for "", which here
/// means the current directory.
static inline NSURL *NVBFileURL(NSString *path) {
    return [NSURL fileURLWithPath:path.length ? path : NSFileManager.defaultManager.currentDirectoryPath];
}

/// An optional '+' or '-' followed by ASCII decimal digits and nothing
/// else; a magnitude beyond UInt64 is invalid. Callers apply their range.
static inline BOOL NVBParseInteger(NSString *s, BOOL *negative, uint64_t *magnitude) {
    NSUInteger i = 0, n = s.length;
    *negative = n && [s characterAtIndex:0] == '-';
    if (n && ([s characterAtIndex:0] == '+' || *negative)) i = 1;
    if (i == n) return NO;
    uint64_t value = 0;
    for (; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
        if (value > (UINT64_MAX - (uint64_t)(c - '0')) / 10) return NO;
        value = value * 10 + (uint64_t)(c - '0');
    }
    *magnitude = value;
    return YES;
}

NS_ASSUME_NONNULL_END
