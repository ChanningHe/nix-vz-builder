#import <Foundation/Foundation.h>
#import <Virtualization/Virtualization.h>
#import "BuildRequest.h"
#import "ControlDir.h"
#import "Options.h"

NS_ASSUME_NONNULL_BEGIN

/// Relays the guest serial console to our stdout, normalizing CRLF to LF.
///
/// The guest tty layer emits "\r\n" line endings, and Nix's log renderer
/// treats a bare CR as "erase the current line" — so without this filter
/// every guest log line shows up empty. Lone CRs (progress bars) are
/// passed through untouched.
@interface NVBConsoleRelay : NSObject

/// Hand this to VZFileHandleSerialPortAttachment as the write side.
@property (readonly) NSFileHandle *guestOutputHandle;

- (void)start;

/// Drain whatever the guest flushed before powering off. Called once,
/// after the VM has stopped.
- (void)finish;

@end

/// Assemble the VZ configuration for one ephemeral build VM.
VZVirtualMachineConfiguration *_Nullable NVBMakeConfiguration(NVBBuildRequest *request, NVBOptions *options,
                                                              NVBControlDir *control, BOOL network,
                                                              NVBConsoleRelay *console, NSError **error);

/// Runs one ephemeral VM to completion. The guest powers itself off after
/// writing the exit-code file; a stop without that file is an
/// infrastructure failure, not a build failure.
@interface NVBVMRunner : NSObject <VZVirtualMachineDelegate>

- (instancetype)initWithConfiguration:(VZVirtualMachineConfiguration *)configuration;

/// Boot the VM and block until the guest stops. Fails on VMM-level
/// failure; returns YES when the guest powered off.
- (BOOL)run:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
