#import "JSON.h"
#include <errno.h>
#include <xlocale.h>

static const NSUInteger MaximumDepth = 512;

typedef struct {
    const uint8_t *bytes;
    NSUInteger length;
    NSUInteger index;
    NSUInteger depth;
} Parser;

static id _Nullable ParseValue(Parser *p, NSString **reason);

static id _Nullable Fail(Parser *p, NSString **reason, NSString *what) {
    *reason = p->index < p->length ? [NSString stringWithFormat:@"%@ at byte %lu", what, (unsigned long)p->index]
                                   : [NSString stringWithFormat:@"%@ at end of input", what];
    return nil;
}

static void SkipWhitespace(Parser *p) {
    while (p->index < p->length) {
        uint8_t b = p->bytes[p->index];
        if (b != ' ' && b != '\t' && b != '\n' && b != '\r') return;
        p->index++;
    }
}

static BOOL IsDigit(uint8_t b) {
    return b >= '0' && b <= '9';
}

static BOOL Consume(Parser *p, uint8_t expected) {
    if (p->index >= p->length || p->bytes[p->index] != expected) return NO;
    p->index++;
    return YES;
}

static id _Nullable ParseLiteral(Parser *p, NSString **reason, const char *text, id value) {
    NSUInteger n = strlen(text);
    if (p->length - p->index < n || memcmp(p->bytes + p->index, text, n) != 0) return Fail(p, reason, @"invalid literal");
    p->index += n;
    return value;
}

static NSUInteger SkipDigits(Parser *p) {
    NSUInteger start = p->index;
    while (p->index < p->length && IsDigit(p->bytes[p->index])) p->index++;
    return p->index - start;
}

static id _Nullable ParseNumber(Parser *p, NSString **reason) {
    NSUInteger start = p->index;
    Consume(p, '-');
    if (Consume(p, '0')) {
        if (p->index < p->length && IsDigit(p->bytes[p->index])) return Fail(p, reason, @"number with a leading zero");
    } else if (SkipDigits(p) == 0) {
        return Fail(p, reason, @"invalid number");
    }
    BOOL integral = YES;
    if (Consume(p, '.')) {
        integral = NO;
        if (SkipDigits(p) == 0) return Fail(p, reason, @"invalid number");
    }
    if (Consume(p, 'e') || Consume(p, 'E')) {
        integral = NO;
        if (!Consume(p, '+')) Consume(p, '-');
        if (SkipDigits(p) == 0) return Fail(p, reason, @"invalid number");
    }
    NSString *text = [[NSString alloc] initWithBytes:p->bytes + start length:p->index - start encoding:NSASCIIStringEncoding];
    if (integral) {
        errno = 0;
        long long value = strtoll_l(text.UTF8String, NULL, 10, LC_C_LOCALE);
        if (errno == 0) return @(value);
    }
    return @(strtod_l(text.UTF8String, NULL, LC_C_LOCALE));
}

static int HexDigit(uint8_t c) {
    if (IsDigit(c)) return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static BOOL ParseHex4(Parser *p, unichar *unit) {
    if (p->length - p->index < 4) return NO;
    unichar value = 0;
    for (NSUInteger i = 0; i < 4; i++) {
        int digit = HexDigit(p->bytes[p->index + i]);
        if (digit < 0) return NO;
        value = (unichar)(value << 4 | digit);
    }
    p->index += 4;
    *unit = value;
    return YES;
}

/// One UTF-8 encoded scalar (RFC 3629: no overlongs, surrogates or values
/// above U+10FFFF), appended as UTF-16.
static BOOL ParseUTF8Scalar(Parser *p, NSMutableData *utf16) {
    uint8_t lead = p->bytes[p->index];
    NSUInteger extra;
    uint32_t scalar;
    uint8_t low = 0x80, high = 0xBF;
    if (lead >= 0xC2 && lead <= 0xDF) {
        extra = 1, scalar = lead & 0x1F;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        extra = 2, scalar = lead & 0x0F;
        if (lead == 0xE0) low = 0xA0;
        if (lead == 0xED) high = 0x9F;
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        extra = 3, scalar = lead & 0x07;
        if (lead == 0xF0) low = 0x90;
        if (lead == 0xF4) high = 0x8F;
    } else {
        return NO;
    }
    if (p->length - p->index <= extra) return NO;
    for (NSUInteger i = 1; i <= extra; i++) {
        uint8_t b = p->bytes[p->index + i];
        if (b < low || b > high) return NO;
        scalar = scalar << 6 | (b & 0x3F);
        low = 0x80, high = 0xBF;
    }
    p->index += extra + 1;
    if (scalar < 0x10000) {
        unichar unit = (unichar)scalar;
        [utf16 appendBytes:&unit length:sizeof unit];
    } else {
        unichar pair[2] = {(unichar)(0xD800 + ((scalar - 0x10000) >> 10)), (unichar)(0xDC00 + ((scalar - 0x10000) & 0x3FF))};
        [utf16 appendBytes:pair length:sizeof pair];
    }
    return YES;
}

static NSString *_Nullable ParseString(Parser *p, NSString **reason) {
    if (!Consume(p, '"')) return Fail(p, reason, @"expected a string");
    NSMutableData *utf16 = [NSMutableData data];
    for (;;) {
        if (p->index >= p->length) return Fail(p, reason, @"unterminated string");
        uint8_t b = p->bytes[p->index];
        if (b == '"') {
            p->index++;
            return [NSString stringWithCharacters:utf16.bytes length:utf16.length / sizeof(unichar)];
        }
        if (b < 0x20) return Fail(p, reason, @"unescaped control character in string");
        if (b >= 0x80) {
            if (!ParseUTF8Scalar(p, utf16)) return Fail(p, reason, @"invalid UTF-8 in string");
            continue;
        }
        p->index++;
        if (b != '\\') {
            unichar unit = b;
            [utf16 appendBytes:&unit length:sizeof unit];
            continue;
        }
        if (p->index >= p->length) return Fail(p, reason, @"unterminated string");
        uint8_t escape = p->bytes[p->index++];
        const char *simple = strchr("\"\\/bfnrt", escape);
        unichar units[2];
        NSUInteger count = 1;
        if (escape && simple) {
            static const unichar decoded[] = {'"', '\\', '/', 0x08, 0x0C, 0x0A, 0x0D, 0x09};
            units[0] = decoded[simple - "\"\\/bfnrt"];
        } else if (escape != 'u') {
            p->index--;
            return Fail(p, reason, @"invalid escape sequence");
        } else if (!ParseHex4(p, &units[0])) {
            return Fail(p, reason, @"invalid \\u escape");
        } else if (CFStringIsSurrogateLowCharacter(units[0])) {
            return Fail(p, reason, @"unpaired surrogate in \\u escape");
        } else if (CFStringIsSurrogateHighCharacter(units[0])) {
            if (!Consume(p, '\\') || !Consume(p, 'u') || !ParseHex4(p, &units[1]) || !CFStringIsSurrogateLowCharacter(units[1])) {
                return Fail(p, reason, @"unpaired surrogate in \\u escape");
            }
            count = 2;
        }
        [utf16 appendBytes:units length:count * sizeof(unichar)];
    }
}

static BOOL Enter(Parser *p, NSString **reason) {
    p->index++;
    if (++p->depth <= MaximumDepth) return YES;
    Fail(p, reason, [NSString stringWithFormat:@"nesting deeper than %lu", (unsigned long)MaximumDepth]);
    return NO;
}

static NSArray *_Nullable ParseArray(Parser *p, NSString **reason) {
    if (!Enter(p, reason)) return nil;
    NSMutableArray *array = [NSMutableArray array];
    SkipWhitespace(p);
    if (!Consume(p, ']')) {
        do {
            id value = ParseValue(p, reason);
            if (!value) return nil;
            [array addObject:value];
            SkipWhitespace(p);
        } while (Consume(p, ','));
        if (!Consume(p, ']')) return Fail(p, reason, @"expected ',' or ']'");
    }
    p->depth--;
    return array;
}

static NSDictionary *_Nullable ParseObject(Parser *p, NSString **reason) {
    if (!Enter(p, reason)) return nil;
    NSMutableDictionary *object = [NSMutableDictionary dictionary];
    SkipWhitespace(p);
    if (!Consume(p, '}')) {
        do {
            SkipWhitespace(p);
            NSString *key = ParseString(p, reason);
            if (!key) return nil;
            SkipWhitespace(p);
            if (!Consume(p, ':')) return Fail(p, reason, @"expected ':'");
            id value = ParseValue(p, reason);
            if (!value) return nil;
            object[key] = value;
            SkipWhitespace(p);
        } while (Consume(p, ','));
        if (!Consume(p, '}')) return Fail(p, reason, @"expected ',' or '}'");
    }
    p->depth--;
    return object;
}

static id ParseValue(Parser *p, NSString **reason) {
    SkipWhitespace(p);
    if (p->index >= p->length) return Fail(p, reason, @"expected a value");
    switch (p->bytes[p->index]) {
    case '{': return ParseObject(p, reason);
    case '[': return ParseArray(p, reason);
    case '"': return ParseString(p, reason);
    case 't': return ParseLiteral(p, reason, "true", @YES);
    case 'f': return ParseLiteral(p, reason, "false", @NO);
    case 'n': return ParseLiteral(p, reason, "null", NSNull.null);
    default:
        if (p->bytes[p->index] == '-' || IsDigit(p->bytes[p->index])) return ParseNumber(p, reason);
        return Fail(p, reason, @"unexpected character");
    }
}

id NVBParseJSON(NSData *data, NSString **reason) {
    Parser p = {data.bytes, data.length, 0, 0};
    id value = ParseValue(&p, reason);
    if (!value) return nil;
    SkipWhitespace(&p);
    if (p.index < p.length) return Fail(&p, reason, @"unexpected data after the top-level value");
    return value;
}
