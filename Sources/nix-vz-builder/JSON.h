#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Strict RFC 8259 JSON (UTF-8, no byte-order mark) to NSDictionary,
/// NSArray, NSString, NSNumber (booleans as @YES/@NO; integers that fit in
/// 64 bits as long long, other numbers as double) and NSNull. Strings keep
/// every code point as written: NSJSONSerialization drops a leading U+FEFF,
/// which would alter derivation environment values. A key that repeats
/// takes the later value. On failure returns nil and sets *reason.
id _Nullable NVBParseJSON(NSData *data, NSString *_Nullable *_Nonnull reason);

NS_ASSUME_NONNULL_END
