#import "VM.h"
#include <fcntl.h>
#include <pwd.h>
#include <unistd.h>

@implementation NVBConsoleRelay {
    NSPipe *_pipe;
    NSFileHandle *_output;
    NSLock *_lock;
    BOOL _pendingCR;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pipe = [NSPipe pipe];
        _output = NSFileHandle.fileHandleWithStandardOutput;
        _lock = [NSLock new];
    }
    return self;
}

- (NSFileHandle *)guestOutputHandle {
    return _pipe.fileHandleForWriting;
}

- (void)start {
    __weak NVBConsoleRelay *weakSelf = self;
    _pipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NVBConsoleRelay *relay = weakSelf;
        if (!relay) return;
        NSData *data = handle.availableData;
        if (data.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        [relay consume:data.bytes length:data.length];
    };
}

// A non-blocking read guarantees we capture the tail (typically the
// failing build's error) without hanging even if the VZ attachment still
// holds the pipe's write end open.
- (void)finish {
    _pipe.fileHandleForReading.readabilityHandler = nil;
    int fd = _pipe.fileHandleForReading.fileDescriptor;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    uint8_t buffer[1 << 16];
    for (;;) {
        ssize_t n = read(fd, buffer, sizeof buffer);
        if (n <= 0) break; // 0 = EOF, -1 = EAGAIN (nothing buffered)
        [self consume:buffer length:(NSUInteger)n];
    }
    [_lock lock];
    _pendingCR = NO; // a trailing lone CR has nothing to erase
    [_lock unlock];
}

// Serialized so the readabilityHandler (FileHandle's queue) and finish
// (caller's thread) never race on _pendingCR or interleave a write.
- (void)consume:(const uint8_t *)bytes length:(NSUInteger)length {
    [_lock lock];
    NSMutableData *result = [NSMutableData dataWithCapacity:length];
    const uint8_t cr = 0x0D;
    for (NSUInteger i = 0; i < length; i++) {
        uint8_t byte = bytes[i];
        if (_pendingCR) {
            _pendingCR = NO;
            if (byte != 0x0A) [result appendBytes:&cr length:1];
        }
        if (byte == cr) {
            _pendingCR = YES;
        } else {
            [result appendBytes:&byte length:1];
        }
    }
    [_output writeData:result];
    [_lock unlock];
}

@end

/// Every VM gets a fresh NIC, and a random MAC takes a new DHCP lease from
/// the host's /24 pool each time. Under the daemon each concurrent build
/// runs as its own build user, so a MAC derived from the euid is never
/// online twice and reuses its lease. Any other user (single-user store,
/// tests) may run concurrent fetchers under one euid, so it stays random.
static VZMACAddress *_Nullable BuildUserMACAddress(void) {
    uid_t uid = geteuid();
    struct passwd *entry = getpwuid(uid);
    if (!entry) return nil;
    NSString *name = [NSString stringWithUTF8String:entry->pw_name];
    if (!name || !([name hasPrefix:@"_nixbld"] || [name hasPrefix:@"nixbld"])) return nil;
    NSString *mac = [NSString stringWithFormat:@"02:6e:76:62:%02x:%02x", (uid >> 8) & 0xff, uid & 0xff];
    return [[VZMACAddress alloc] initWithString:mac];
}

static VZVirtioFileSystemDeviceConfiguration *DirectoryShare(NSString *tag, NSString *path, BOOL readOnly) {
    VZVirtioFileSystemDeviceConfiguration *device = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:tag];
    VZSharedDirectory *directory = [[VZSharedDirectory alloc] initWithURL:NVBFileURL(path) readOnly:readOnly];
    device.share = [[VZSingleDirectoryShare alloc] initWithDirectory:directory];
    return device;
}

static VZVirtioFileSystemDeviceConfiguration *_Nullable RosettaShare(NSError **error) {
    switch (VZLinuxRosettaDirectoryShare.availability) {
    case VZLinuxRosettaAvailabilityNotInstalled:
        *error = NVBError(@"Rosetta is required for x86_64-linux builds but is not installed; run: softwareupdate --install-rosetta");
        return nil;
    case VZLinuxRosettaAvailabilityNotSupported:
        *error = NVBError(@"Rosetta is not supported on this machine; x86_64-linux builds are unavailable");
        return nil;
    default:
        break;
    }
    NSError *underlying = nil;
    VZLinuxRosettaDirectoryShare *share = [[VZLinuxRosettaDirectoryShare alloc] initWithError:&underlying];
    if (!share) {
        *error = NVBError(underlying.description);
        return nil;
    }
    VZVirtioFileSystemDeviceConfiguration *device = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"rosetta"];
    device.share = share;
    return device;
}

VZVirtualMachineConfiguration *NVBMakeConfiguration(NVBBuildRequest *request, NVBOptions *options,
                                                    NVBControlDir *control, BOOL network,
                                                    NVBConsoleRelay *console, NSError **error) {
    VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
    config.CPUCount = (NSUInteger)options.cpus;
    config.memorySize = options.memoryBytes;

    VZLinuxBootLoader *bootLoader = [[VZLinuxBootLoader alloc] initWithKernelURL:options.kernelURL];
    bootLoader.initialRamdiskURL = options.initramfsURL;
    // The guest RTC has second granularity, leaving the guest clock up to
    // 1s behind the host; host-written virtiofs mtimes then appear "in the
    // future" and make warns about clock skew. The init sets the clock
    // from this value plus a small lead instead.
    uint64_t now = (uint64_t)NSDate.date.timeIntervalSince1970;
    NSMutableArray<NSString *> *commandLine = [NSMutableArray arrayWithObjects:
        @"console=hvc0", @"panic=-1",
        [NSString stringWithFormat:@"nvb.now=%llu", now],
        [NSString stringWithFormat:@"nvb.scratch=%ld", (long)options.scratchBytes], nil];
    [commandLine addObject:options.debug ? @"nvb.debug=1" : @"quiet"];
    BOOL rosetta = [request.system isEqualToString:@"x86_64-linux"];
    if (rosetta) [commandLine addObject:@"nvb.rosetta=1"];
    if (network) {
        [commandLine addObject:@"nvb.net=1"];
        VZVirtioNetworkDeviceConfiguration *nic = [[VZVirtioNetworkDeviceConfiguration alloc] init];
        nic.attachment = [[VZNATNetworkDeviceAttachment alloc] init];
        VZMACAddress *mac = BuildUserMACAddress();
        if (mac) nic.MACAddress = mac;
        config.networkDevices = @[nic];
    }
    bootLoader.commandLine = [commandLine componentsJoinedByString:@" "];
    config.bootLoader = bootLoader;

    // Guest console -> CRLF-normalizing relay -> our stdout, which Nix
    // attaches to the build log pty.
    VZVirtioConsoleDeviceSerialPortConfiguration *serialPort = [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
    serialPort.attachment = [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:nil
                                                                            fileHandleForWriting:console.guestOutputHandle];
    config.serialPorts = @[serialPort];

    config.entropyDevices = @[[[VZVirtioEntropyDeviceConfiguration alloc] init]];

    // Backs the guest's swap only; its contents are worthless after the
    // build, so the host never needs to flush them.
    NSError *underlying = nil;
    VZDiskImageStorageDeviceAttachment *scratch =
        [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:control.scratchImage readOnly:NO
                                                    cachingMode:VZDiskImageCachingModeAutomatic
                                            synchronizationMode:VZDiskImageSynchronizationModeNone
                                                          error:&underlying];
    if (!scratch) {
        *error = NVBError([NSString stringWithFormat:@"cannot attach scratch image %@: %@",
                                                     control.scratchImage.path, underlying.localizedDescription]);
        return nil;
    }
    config.storageDevices = @[[[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:scratch]];

    NSMutableArray<VZDirectorySharingDeviceConfiguration *> *shares = [NSMutableArray arrayWithObjects:
        DirectoryShare(@"nix-store", request.realStoreDir, NO),
        DirectoryShare(@"nvb-top", request.topTmpDir, NO), nil];
    if (rosetta) {
        VZVirtioFileSystemDeviceConfiguration *share = RosettaShare(error);
        if (!share) return nil;
        [shares addObject:share];
    }
    config.directorySharingDevices = shares;

    if (![config validateWithError:&underlying]) {
        *error = NVBError([@"invalid VM configuration: " stringByAppendingString:underlying.localizedDescription]);
        return nil;
    }
    return config;
}

@implementation NVBVMRunner {
    dispatch_queue_t _queue;
    VZVirtualMachine *_vm;
    dispatch_semaphore_t _finished;
    NSError *_failure;
}

- (instancetype)initWithConfiguration:(VZVirtualMachineConfiguration *)configuration {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("systems.nvb.vm", DISPATCH_QUEUE_SERIAL);
        _vm = [[VZVirtualMachine alloc] initWithConfiguration:configuration queue:_queue];
        _finished = dispatch_semaphore_create(0);
        dispatch_sync(_queue, ^{ self->_vm.delegate = self; });
    }
    return self;
}

- (BOOL)run:(NSError **)error {
    dispatch_async(_queue, ^{
        [self->_vm startWithCompletionHandler:^(NSError *startError) {
            if (!startError) return;
            self->_failure = NVBError([@"VM failed to start: " stringByAppendingString:startError.localizedDescription]);
            dispatch_semaphore_signal(self->_finished);
        }];
    });
    dispatch_semaphore_wait(_finished, DISPATCH_TIME_FOREVER);
    if (_failure) {
        *error = _failure;
        return NO;
    }
    return YES;
}

- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)virtualMachine {
    dispatch_semaphore_signal(_finished);
}

- (void)virtualMachine:(VZVirtualMachine *)virtualMachine didStopWithError:(NSError *)stopError {
    _failure = NVBError([@"VM stopped with error: " stringByAppendingString:stopError.localizedDescription]);
    dispatch_semaphore_signal(_finished);
}

@end
