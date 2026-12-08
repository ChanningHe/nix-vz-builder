#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// CLI options. Flags (passed via the `args` field of the external-builders
/// nix.conf entry) take precedence over NVB_* environment variables.
@interface NVBOptions : NSObject

@property (readonly, copy) NSString *guestDir;
@property (readonly) NSInteger cpus;
@property (readonly) uint64_t memoryBytes;
@property (readonly) NSInteger scratchBytes;
@property (readonly) BOOL debug;
@property (readonly, copy) NSString *buildRequestPath;

@property (readonly) NSURL *kernelURL;
@property (readonly) NSURL *initramfsURL;

+ (nullable instancetype)parseArguments:(NSArray<NSString *> *)arguments error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
