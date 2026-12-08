#import <Foundation/Foundation.h>
#import "BuildRequest.h"
#import "Options.h"

NS_ASSUME_NONNULL_BEGIN

/// The control directory `<topTmpDir>/.nvb/` shared with the guest via the
/// "nvb-top" virtiofs share. The host writes `run.sh`, `outputs` (one store
/// path per line, for the guest's copy-out), the sparse `scratch.img` (the
/// guest's swap device) and, for builds with network access, the host's CA
/// bundle and `/etc/services`; the guest writes `exit-code` just before
/// powering off.
/// Code point order, the order of run.sh variables and outputs lines.
NSArray<NSString *> *NVBSortedByCodePoint(NSArray<NSString *> *strings);

@interface NVBControlDir : NSObject

@property (readonly) NSURL *path;
@property (readonly) NSURL *scratchImage;

+ (nullable instancetype)createForRequest:(NVBBuildRequest *)request options:(NVBOptions *)options
                                  network:(BOOL)network debug:(NVBDebugLog)debug error:(NSError **)error;

- (BOOL)readExitCode:(int32_t *)code;

@end

NS_ASSUME_NONNULL_END
