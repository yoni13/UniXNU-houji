// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamd: the houji camera as a CoreMediaIO extension device for iOS 27. CMCapture (in mediaserverd) takes CMIOExtension devices
// as capture sources (FigCaptureCMIOExtensionSessionDeviceDelegate); providers are launchd daemons announced through the launch event
// com.apple.cmio.registerassistantservice.system-extensions.matching with their CMIOExtensionBundleIdentifier, and name their mach
// service in the embedded Info.plist (CMIOExtension / CMIOExtensionMachServiceName), as ContinuityCaptureAgent on 24B156 does.
// Stage A1: one device, one 1280x720 420v stream at 30 frames a second of synthetic colour bars with a moving bar. The frames from the
// kernel's camera path replace the synthetic ones once it delivers them. Log: /private/var/tmp/houjicamd.log.
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMediaIO/CMIOExtension.h>
#include <mach/mach_time.h>
// Exported by the iOS 27 CoreMediaIO (CoreMediaIO.tbd) but not declared in the macOS SDK headers.
FOUNDATION_EXTERN CMIOExtensionProperty const CMIOExtensionPropertyDeviceManufacturer;
#include <stdarg.h>
#include <stdio.h>

static FILE *gLog;
static void logf_(const char *fmt, ...) {
    if (!gLog) gLog = fopen("/private/var/tmp/houjicamd.log", "a");
    if (!gLog) return;
    va_list ap; va_start(ap, fmt);
    fprintf(gLog, "%.3f ", CFAbsoluteTimeGetCurrent()); vfprintf(gLog, fmt, ap); fputc('\n', gLog); fflush(gLog);
    va_end(ap);
}

enum { kWidth = 1280, kHeight = 720, kFps = 30 };

@interface HCStreamSource : NSObject <CMIOExtensionStreamSource>
@property(nonatomic, strong) CMIOExtensionStream *stream;
@end
@interface HCDeviceSource : NSObject <CMIOExtensionDeviceSource>
@property(nonatomic, strong) CMIOExtensionDevice *device;
@property(nonatomic, strong) HCStreamSource *streamSource;
@end
@interface HCProviderSource : NSObject <CMIOExtensionProviderSource>
@property(nonatomic, strong) CMIOExtensionProvider *provider;
@property(nonatomic, strong) HCDeviceSource *deviceSource;
@end

@implementation HCStreamSource {
    CMIOExtensionStreamFormat *_format;
    CMVideoFormatDescriptionRef _description;
    CVPixelBufferPoolRef _pool;
    dispatch_source_t _timer;
    dispatch_queue_t _queue;
    uint64_t _frame;
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _queue = dispatch_queue_create("houjicamd.frames", DISPATCH_QUEUE_SERIAL);
    CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kWidth, kHeight, NULL, &_description);
    CMTime duration = CMTimeMake(1, kFps);
    _format = [[CMIOExtensionStreamFormat alloc] initWithFormatDescription:_description maxFrameDuration:duration minFrameDuration:duration
                                                       validFrameDurations:nil];
    NSDictionary *attributes = @{(id)kCVPixelBufferWidthKey: @(kWidth), (id)kCVPixelBufferHeightKey: @(kHeight),
                                 (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                                 (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &_pool);
    return self;
}
- (NSArray<CMIOExtensionStreamFormat *> *)formats { return @[_format]; }
- (NSSet<CMIOExtensionProperty> *)availableProperties {
    return [NSSet setWithObjects:CMIOExtensionPropertyStreamActiveFormatIndex, CMIOExtensionPropertyStreamFrameDuration, nil];
}
- (CMIOExtensionStreamProperties *)streamPropertiesForProperties:(NSSet<CMIOExtensionProperty> *)properties error:(NSError **)outError {
    logf_("stream properties asked: %s", [[properties allObjects] componentsJoinedByString:@","].UTF8String);
    CMIOExtensionStreamProperties *p = [CMIOExtensionStreamProperties streamPropertiesWithDictionary:@{}];
    if ([properties containsObject:CMIOExtensionPropertyStreamActiveFormatIndex]) p.activeFormatIndex = @0;
    if ([properties containsObject:CMIOExtensionPropertyStreamFrameDuration]) {
        CMTime d = CMTimeMake(1, kFps);
        p.frameDuration = CFBridgingRelease(CMTimeCopyAsDictionary(d, kCFAllocatorDefault));
    }
    return p;
}
- (BOOL)setStreamProperties:(CMIOExtensionStreamProperties *)streamProperties error:(NSError **)outError { return YES; }
- (BOOL)authorizedToStartStreamForClient:(CMIOExtensionClient *)client {
    logf_("authorize client pid %d", client.pid);
    return YES;
}
// Colour bars (Y and CbCr of the eight 75 % bars) with a white bar moving down, so a live stream is visibly live.
- (void)fill:(CVPixelBufferRef)buffer {
    static const uint8_t bars[8][3] = {{180, 128, 128}, {162, 44, 142}, {131, 156, 44}, {112, 72, 58},
                                       {84, 184, 198}, {65, 100, 212}, {35, 212, 114}, {16, 128, 128}};
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), *uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), uvs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    const unsigned moving = (unsigned)((_frame * 8) % kHeight);
    for (unsigned r = 0; r < kHeight; ++r) {
        const bool bar = r >= moving && r < moving + 24;
        uint8_t *row = y + r * ys;
        for (unsigned c = 0; c < kWidth; ++c) row[c] = bar ? 235 : bars[c * 8 / kWidth][0];
    }
    for (unsigned r = 0; r < kHeight / 2; ++r) {
        const bool bar = r * 2 >= moving && r * 2 < moving + 24;
        uint8_t *row = uv + r * uvs;
        for (unsigned c = 0; c < kWidth / 2; ++c) {
            const unsigned b = c * 2 * 8 / kWidth;
            row[2 * c] = bar ? 128 : bars[b][1]; row[2 * c + 1] = bar ? 128 : bars[b][2];
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
}
- (void)emit {
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &buffer) != kCVReturnSuccess || !buffer) {
        if (_frame % 30 == 0) logf_("no pixel buffer");
        ++_frame; return;
    }
    [self fill:buffer];
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CMSampleTimingInfo timing = {CMTimeMake(1, kFps), CMTimeMake((int64_t)now, 1000000000), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, buffer, true, NULL, NULL, _description, &timing, &sample);
    if (status == noErr && sample) {
        [self.stream sendSampleBuffer:sample discontinuity:CMIOExtensionStreamDiscontinuityFlagNone hostTimeInNanoseconds:now];
        CFRelease(sample);
    }
    CVPixelBufferRelease(buffer);
    if (_frame % 300 == 0) logf_("frame %llu sent (status %d)", (unsigned long long)_frame, (int)status);
    ++_frame;
}
- (BOOL)startStreamAndReturnError:(NSError **)outError {
    logf_("start stream");
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / kFps, NSEC_PER_MSEC);
    __weak HCStreamSource *weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf emit]; });
    dispatch_resume(_timer);
    return YES;
}
- (BOOL)stopStreamAndReturnError:(NSError **)outError {
    logf_("stop stream after %llu frames", (unsigned long long)_frame);
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    return YES;
}
@end

@implementation HCDeviceSource
- (NSSet<CMIOExtensionProperty> *)availableProperties {
    return [NSSet setWithObjects:CMIOExtensionPropertyDeviceModel, CMIOExtensionPropertyDeviceTransportType,
                                 CMIOExtensionPropertyDeviceIsSuspended, CMIOExtensionPropertyDeviceManufacturer, nil];
}
// Transport USB ('usb '), as an external camera reports it: CMCapture treats a device on the built-in transport as one of the phone's
// own (ISP) cameras (houjicamd A1 with 'bltn': cameracaptured restarted every 6 s after each connection, root501).
- (CMIOExtensionDeviceProperties *)devicePropertiesForProperties:(NSSet<CMIOExtensionProperty> *)properties error:(NSError **)outError {
    logf_("device properties asked: %s", [[properties allObjects] componentsJoinedByString:@","].UTF8String);
    CMIOExtensionDeviceProperties *p = [CMIOExtensionDeviceProperties devicePropertiesWithDictionary:@{}];
    if ([properties containsObject:CMIOExtensionPropertyDeviceModel]) p.model = @"houji tele S5KJN1";
    if ([properties containsObject:CMIOExtensionPropertyDeviceTransportType]) p.transportType = @(0x75736220);
    if ([properties containsObject:CMIOExtensionPropertyDeviceIsSuspended]) p.suspended = @NO;
    if ([properties containsObject:CMIOExtensionPropertyDeviceManufacturer])
        [p setPropertyState:[CMIOExtensionPropertyState propertyStateWithValue:@"Xiaomi"] forProperty:CMIOExtensionPropertyDeviceManufacturer];
    return p;
}
- (BOOL)setDeviceProperties:(CMIOExtensionDeviceProperties *)deviceProperties error:(NSError **)outError { return YES; }
@end

@implementation HCProviderSource
- (BOOL)connectClient:(CMIOExtensionClient *)client error:(NSError **)outError {
    logf_("client connected: pid %d", client.pid);
    return YES;
}
- (void)disconnectClient:(CMIOExtensionClient *)client { logf_("client disconnected: pid %d", client.pid); }
- (NSSet<CMIOExtensionProperty> *)availableProperties {
    return [NSSet setWithObjects:CMIOExtensionPropertyProviderName, CMIOExtensionPropertyProviderManufacturer, nil];
}
- (CMIOExtensionProviderProperties *)providerPropertiesForProperties:(NSSet<CMIOExtensionProperty> *)properties error:(NSError **)outError {
    logf_("provider properties asked: %s", [[properties allObjects] componentsJoinedByString:@","].UTF8String);
    CMIOExtensionProviderProperties *p = [CMIOExtensionProviderProperties providerPropertiesWithDictionary:@{}];
    if ([properties containsObject:CMIOExtensionPropertyProviderName]) p.name = @"Houji Camera";
    if ([properties containsObject:CMIOExtensionPropertyProviderManufacturer]) p.manufacturer = @"Xiaomi";
    return p;
}
- (BOOL)setProviderProperties:(CMIOExtensionProviderProperties *)providerProperties error:(NSError **)outError { return YES; }
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        logf_("houjicamd starting (pid %d)", getpid());
        HCProviderSource *providerSource = [HCProviderSource new];
        CMIOExtensionProvider *provider = [CMIOExtensionProvider providerWithSource:providerSource clientQueue:nil];
        providerSource.provider = provider;
        HCDeviceSource *deviceSource = [HCDeviceSource new];
        NSUUID *deviceID = [[NSUUID alloc] initWithUUIDString:@"6B6F7568-6A69-4361-6D65-726154656C65"];
        CMIOExtensionDevice *device = [CMIOExtensionDevice deviceWithLocalizedName:@"Houji Camera" deviceID:deviceID legacyDeviceID:nil
                                                                            source:deviceSource];
        deviceSource.device = device;
        HCStreamSource *streamSource = [HCStreamSource new];
        NSUUID *streamID = [[NSUUID alloc] initWithUUIDString:@"6B6F7568-6A69-5374-7265-616D30303031"];
        CMIOExtensionStream *stream = [CMIOExtensionStream streamWithLocalizedName:@"Houji Camera video" streamID:streamID
                                                                         direction:CMIOExtensionStreamDirectionSource
                                                                         clockType:CMIOExtensionStreamClockTypeHostTime source:streamSource];
        streamSource.stream = stream;
        deviceSource.streamSource = streamSource;
        NSError *error = nil;
        if (![device addStream:stream error:&error]) logf_("addStream failed: %s", error.description.UTF8String);
        if (![provider addDevice:device error:&error]) logf_("addDevice failed: %s", error.description.UTF8String);
        logf_("starting service");
        [CMIOExtensionProvider startServiceWithProvider:provider];
        logf_("service started; running");
        CFRunLoopRun();
    }
    return 0;
}
