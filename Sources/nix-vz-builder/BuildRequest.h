#import <Foundation/Foundation.h>
#import "Common.h"

NS_ASSUME_NONNULL_BEGIN

/// The build environment description Nix passes to an external builder.
/// Protocol documented in the Nix manual under the `external-builders`
/// setting; this is `"version": 1`.
@interface NVBBuildRequest : NSObject

@property (readonly) NSInteger version;
@property (readonly, copy) NSString *system;
@property (readonly, copy) NSString *builder;
@property (readonly, copy) NSArray<NSString *> *args;
@property (readonly, copy) NSDictionary<NSString *, NSString *> *env;
@property (readonly, copy) NSArray<NSString *> *inputPaths;
@property (readonly, copy) NSDictionary<NSString *, NSString *> *outputs;
@property (readonly, copy) NSString *storeDir;
@property (readonly, copy) NSString *realStoreDir;
@property (readonly, copy) NSString *tmpDir;
@property (readonly, copy) NSString *tmpDirInSandbox;
@property (readonly, copy) NSString *topTmpDir;

+ (nullable instancetype)loadFromPath:(NSString *)path error:(NSError **)error;

/// The derivation's attributes from `.attrs.json` for `__structuredAttrs`
/// derivations, nil otherwise or when the file is unusable.
- (nullable NSDictionary<NSString *, id> *)structuredAttrsWithDebug:(NVBDebugLog)debug;

/// Fixed-output derivations (fetchers) are the only builds that get a
/// network device: their output is verified by hash, matching the trust
/// model of Nix's own sandbox, which also allows FODs network access.
- (BOOL)isFixedOutputWithAttrs:(nullable NSDictionary<NSString *, id> *)attrs;

/// Nix matches required features against the machine's own
/// `system-features`, not against the external builder, so a derivation
/// needing something the VM lacks (e.g. kvm) can still reach us.
/// Non-structured derivations carry the list space-separated in env.
- (NSSet<NSString *> *)requiredSystemFeaturesWithAttrs:(nullable NSDictionary<NSString *, id> *)attrs;

@end

NS_ASSUME_NONNULL_END
