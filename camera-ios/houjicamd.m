// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamd: the houji camera as a CoreMediaIO extension device for iOS 27. CMCapture (in mediaserverd) takes CMIOExtension devices
// as capture sources (FigCaptureCMIOExtensionSessionDeviceDelegate); providers are launchd daemons announced through the launch event
// com.apple.cmio.registerassistantservice.system-extensions.matching with their CMIOExtensionBundleIdentifier, and name their mach
// service in the embedded Info.plist (CMIOExtension / CMIOExtensionMachServiceName), as ContinuityCaptureAgent on 24B156 does.
// One device, one 1280x720 420v stream at 30 frames a second. Stage A2: the frames are the tele camera's, from the kernel's
// HoujiCameraFrames user client (package/HoujiCameraService.cpp: 4080x3072 RAW10 GRBG, 5104 bytes a line, two read-only buffers);
// a 16:9 crop, one 2x2 Bayer quad an output pixel, BT.601 video range. Without the service, or until its first frame, synthetic
// colour bars with a moving bar (stage A1). Log: /private/var/tmp/houjicamd.log.
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMediaIO/CMIOExtension.h>
#include <mach/mach_time.h>
#include <mach/mach.h>
#include <objc/message.h>
// IOKit.framework is in the iPhoneOS SDK without its headers: the few calls used here.
typedef mach_port_t io_object_t;
typedef io_object_t io_service_t, io_connect_t;
extern const mach_port_t kIOMainPortDefault;
CFMutableDictionaryRef IOServiceNameMatching(const char *name);
io_service_t IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching);
kern_return_t IOServiceOpen(io_service_t service, task_port_t owningTask, uint32_t type, io_connect_t *connect);
kern_return_t IOServiceClose(io_connect_t connect);
kern_return_t IOObjectRelease(io_object_t object);
kern_return_t IOConnectCallScalarMethod(mach_port_t connection, uint32_t selector, const uint64_t *input, uint32_t inputCnt,
                                        uint64_t *output, uint32_t *outputCnt);
kern_return_t IOConnectMapMemory64(io_connect_t connect, uint32_t memoryType, task_port_t intoTask, mach_vm_address_t *atAddress,
                                   mach_vm_size_t *ofSize, uint32_t options);
kern_return_t IOConnectUnmapMemory64(io_connect_t connect, uint32_t memoryType, task_port_t fromTask, mach_vm_address_t atAddress);
enum { kHCAnywhere = 1 };
// Exported by the iOS 27 CoreMediaIO (CoreMediaIO.tbd) but not declared in the macOS SDK headers.
FOUNDATION_EXTERN CMIOExtensionProperty const CMIOExtensionPropertyDeviceManufacturer;
#include <stdarg.h>
#include <stdio.h>
#include <math.h>
#include <unistd.h>

extern void *os_transaction_create(const char *description);
extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
enum { kMemorystatusCmdSetJetsamTaskLimit = 6 };
static void *gDaemonTx;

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
    NSArray<CMIOExtensionStreamFormat *> *_formats;
    CMVideoFormatDescriptionRef _descriptions[2];
    CVPixelBufferPoolRef _pools[2];
    NSUInteger _activeFormatIndex;
    dispatch_source_t _timer;
    dispatch_queue_t _queue;
    uint64_t _frame;
    io_connect_t _connect;              // the kernel's frames, 0 without them
    mach_vm_address_t _raw[2];
    uint64_t _rawWidth, _rawHeight, _rawPitch, _lastSeq, _camera, _overruns;
    volatile BOOL _streaming;
    uint16_t _sxs[kWidth];
    uint8_t _gamma[1025];
    float _gain, _rGain, _bGain;
    uint8_t _lutR[256], _lutG[256], _lutB[256];
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    _queue = dispatch_queue_create("houjicamd.frames", DISPATCH_QUEUE_SERIAL);
    for (int i = 0; i <= 1024; ++i) {
        int out = (int)(255.0f * powf((float)i / 1024.0f, 1.0f / 2.2f) + 0.5f);
        _gamma[i] = (uint8_t)(out < 0 ? 0 : (out > 255 ? 255 : out));
    }
    static const OSType kPixelFormats[2] = {
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    };
    CMTime duration = CMTimeMake(1, kFps);
    NSMutableArray<CMIOExtensionStreamFormat *> *fmts = [NSMutableArray arrayWithCapacity:2];
    for (int i = 0; i < 2; ++i) {
        CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kPixelFormats[i], kWidth, kHeight, NULL, &_descriptions[i]);
        [fmts addObject:[[CMIOExtensionStreamFormat alloc] initWithFormatDescription:_descriptions[i] maxFrameDuration:duration
                                                                    minFrameDuration:duration validFrameDurations:nil]];
        // Write-combined IOSurface (kIOSurfaceMapWriteCombineCache = 4 << 8): CPU writes bypass L1/L2/L3 cache straight to DRAM
        // so Adreno GPU never reads stale 64-byte cache lines when objects move (root660).
        NSDictionary *attributes = @{(id)kCVPixelBufferWidthKey: @(kWidth), (id)kCVPixelBufferHeightKey: @(kHeight),
                                     (id)kCVPixelBufferPixelFormatTypeKey: @(kPixelFormats[i]),
                                     (id)kCVPixelBufferIOSurfacePropertiesKey: @{@"IOSurfaceCacheMode": @(4 << 8)}};
        CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &_pools[i]);
    }
    _formats = [fmts copy];
    _activeFormatIndex = 0;
    return self;
}
- (NSArray<CMIOExtensionStreamFormat *> *)formats { return _formats; }
- (NSSet<CMIOExtensionProperty> *)availableProperties {
    return [NSSet setWithObjects:CMIOExtensionPropertyStreamActiveFormatIndex, CMIOExtensionPropertyStreamFrameDuration, nil];
}
- (CMIOExtensionStreamProperties *)streamPropertiesForProperties:(NSSet<CMIOExtensionProperty> *)properties error:(NSError **)outError {
    logf_("stream properties asked: %s", [[properties allObjects] componentsJoinedByString:@","].UTF8String);
    CMIOExtensionStreamProperties *p = [CMIOExtensionStreamProperties streamPropertiesWithDictionary:@{}];
    if ([properties containsObject:CMIOExtensionPropertyStreamActiveFormatIndex]) p.activeFormatIndex = @(_activeFormatIndex);
    if ([properties containsObject:CMIOExtensionPropertyStreamFrameDuration]) {
        CMTime d = CMTimeMake(1, kFps);
        p.frameDuration = CFBridgingRelease(CMTimeCopyAsDictionary(d, kCFAllocatorDefault));
    }
    return p;
}
- (BOOL)setStreamProperties:(CMIOExtensionStreamProperties *)streamProperties error:(NSError **)outError {
    if (streamProperties.activeFormatIndex) {
        NSUInteger idx = streamProperties.activeFormatIndex.unsignedIntegerValue;
        if (idx < _formats.count) {
            _activeFormatIndex = idx;
            logf_("set activeFormatIndex -> %lu", (unsigned long)_activeFormatIndex);
        }
    }
    return YES;
}
- (BOOL)authorizedToStartStreamForClient:(CMIOExtensionClient *)client {
    SEL sel = sel_registerName("authorizationStatusForMediaType:");
    NSInteger st = [client respondsToSelector:sel]
        ? ((NSInteger (*)(id, SEL, CMMediaType))objc_msgSend)(client, sel, kCMMediaType_Video)
        : -1;
    logf_("authorize client pid %d (video auth status %ld)", client.pid, (long)st);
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
// The kernel's stream: open the service, start it, map both buffers. Leaves _connect 0 when anything fails (synthetic frames then).
- (void)openCamera {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("HoujiCameraFrames"));
    if (!service) { logf_("no HoujiCameraFrames service"); return; }
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &_connect);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) { logf_("HoujiCameraFrames open: 0x%x", kr); _connect = 0; return; }
    uint64_t out[4] = {}; uint32_t n = 4;
    // Retry briefly on kIOReturnBusy (0xe00002d5): stopStream returns while cameraThread is still powering down (~50-200 ms).
    for (int attempt = 0; attempt < 25; ++attempt) {
        n = 4;
        kr = IOConnectCallScalarMethod(_connect, 0, NULL, 0, out, &n);
        if (kr != (kern_return_t)0xe00002d5) break;
        usleep(40000);
    }
    if (kr != KERN_SUCCESS) { logf_("HoujiCameraFrames start: 0x%x", kr); IOServiceClose(_connect); _connect = 0; return; }
    _rawWidth = out[0]; _rawHeight = out[1]; _rawPitch = out[2];
    for (uint32_t i = 0; i < 2; ++i) {
        mach_vm_size_t size = 0;
        kr = IOConnectMapMemory64(_connect, i, mach_task_self(), &_raw[i], &size, kHCAnywhere);
        if (kr != KERN_SUCCESS) { logf_("HoujiCameraFrames map %u: 0x%x", i, kr); [self closeCamera]; return; }
    }
    _lastSeq = 0;
    _overruns = 0;
    const uint64_t left = 16, usableW = _rawWidth > 32 ? (_rawWidth - 32) : _rawWidth;
    for (unsigned x = 0; x < kWidth; ++x) _sxs[x] = (uint16_t)((left + x * usableW / kWidth) & ~1u);
    logf_("camera stream %llux%llu pitch %llu", (unsigned long long)_rawWidth, (unsigned long long)_rawHeight, (unsigned long long)_rawPitch);
}
- (void)closeCamera {
    if (!_connect) return;
    IOConnectCallScalarMethod(_connect, 2, NULL, 0, NULL, NULL);
    for (uint32_t i = 0; i < 2; ++i) if (_raw[i]) { IOConnectUnmapMemory64(_connect, i, mach_task_self(), _raw[i]); _raw[i] = 0; }
    IOServiceClose(_connect);
    _connect = 0;
    logf_("camera stream closed after %llu camera frames", (unsigned long long)_camera);
}
// The newest kernel frame into the 420v buffer: 1 = filled, 0 = no frame yet, -1 = torn (buffer overwritten mid-read, skip).
- (int)fillFromCamera:(CVPixelBufferRef)buffer {
    if (!_connect) return 0;
    uint64_t st[6] = {}; uint32_t n = 6;
    // Phase-lock to kernel buf_done: wait up to 40 ms for a fresh sequence so we start reading immediately after cleanInvalidate
    // (~40 ms before the IFE can wrap around onto this buffer in the 2-buffer ring).
    for (int wait = 0; wait < 40 && _streaming; ++wait) {
        n = 6;
        if (IOConnectCallScalarMethod(_connect, 1, NULL, 0, st, &n) != KERN_SUCCESS) return 0;
        if (st[0] && st[0] != _lastSeq && st[1] <= 1 && _raw[st[1]]) break;
        usleep(1000);
    }
    if (!st[0] || st[1] > 1 || !_raw[st[1]]) return 0;
    const uint64_t seq0 = st[0];
    _lastSeq = seq0;
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint8_t *raw = (const uint8_t *)_raw[st[1]];
    // 16:9 out of the 4:3 frame, trimming 16 edge columns on each side (sensor optical-black/border artifact).
    const uint64_t left = 16, usableW = _rawWidth > 32 ? (_rawWidth - 32) : _rawWidth;
    const uint64_t rows = usableW * kHeight / kWidth, top = ((_rawHeight - rows) / 2) & ~1ull;
    // The 8 high bits of pixel x of a MIPI RAW10 line: byte (x / 4) * 5 + x % 4.
    #define HC_PX(line, x) ((line)[((x) >> 2) * 5 + ((x) & 3)])
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *yp = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), *uvp = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), uvs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    const uint16_t *sxs = _sxs;
    // Lightweight AE + Gray-World AWB + black-level subtraction (S5KJN1 OB=64 in RAW10 -> 16 in 8-bit) + sRGB gamma LUTs.
    if (_gain < 1.0f) { _gain = 4.0f; _rGain = 1.35f; _bGain = 1.45f; }
    uint64_t sumR = 0, sumG = 0, sumB = 0;
    unsigned samples = 0;
    for (unsigned gy = 1; gy < 18; ++gy) {
        const uint64_t sy = (top + (gy * rows / 18)) & ~1ull;
        const uint8_t *l0 = raw + sy * _rawPitch, *l1 = l0 + _rawPitch;
        for (unsigned gx = 1; gx < 32; ++gx) {
            const unsigned sx = sxs[gx * kWidth / 32];
            int g = ((int)HC_PX(l0, sx) + (int)HC_PX(l1, sx + 1)) / 2 - 16;
            int r = (int)HC_PX(l0, sx + 1) - 16;
            int b = (int)HC_PX(l1, sx) - 16;
            if (g > 0) sumG += (uint64_t)g;
            if (r > 0) sumR += (uint64_t)r;
            if (b > 0) sumB += (uint64_t)b;
            ++samples;
        }
    }
    const float gMean = samples ? (float)sumG / (float)samples : 16.0f;
    const float rMean = samples ? (float)sumR / (float)samples : 16.0f;
    const float bMean = samples ? (float)sumB / (float)samples : 16.0f;
    float targetGain = gMean > 1.0f ? (52.0f / gMean) : 12.0f;
    if (targetGain < 1.0f) targetGain = 1.0f;
    if (targetGain > 12.0f) targetGain = 12.0f;
    _gain = _gain * 0.85f + targetGain * 0.15f;
    float tR = rMean > 2.0f ? (gMean / rMean) : 1.35f;
    float tB = bMean > 2.0f ? (gMean / bMean) : 1.45f;
    if (tR < 0.85f) tR = 0.85f; if (tR > 2.2f) tR = 2.2f;
    if (tB < 0.85f) tB = 0.85f; if (tB > 2.2f) tB = 2.2f;
    _rGain = _rGain * 0.90f + tR * 0.10f;
    _bGain = _bGain * 0.90f + tB * 0.10f;
    const float gains[3] = { _gain * _rGain * (1024.0f / 239.0f), _gain * (1024.0f / 239.0f), _gain * _bGain * (1024.0f / 239.0f) };
    uint8_t *luts[3] = { _lutR, _lutG, _lutB };
    const uint8_t *gamma = _gamma;
    for (int c = 0; c < 3; ++c) {
        const float sc = gains[c];
        uint8_t *lut = luts[c];
        for (int v = 0; v <= 16; ++v) lut[v] = 0;
        for (int v = 17; v < 256; ++v) {
            int idx = (int)((float)(v - 16) * sc + 0.5f);
            lut[v] = gamma[idx > 1024 ? 1024 : idx];
        }
    }
    const uint8_t *lutR = _lutR, *lutG = _lutG, *lutB = _lutB;
    const BOOL fullRange = (_activeFormatIndex == 0);
    if (fullRange) {
        for (unsigned y = 0; y < kHeight; ++y) {
            const uint64_t sy = (top + y * rows / kHeight) & ~1ull;
            const uint8_t *l0 = raw + sy * _rawPitch, *l1 = l0 + _rawPitch;
            uint8_t *yr = yp + y * ys;
            if (!(y & 1)) {
                uint8_t *uvr = uvp + (y >> 1) * uvs;
                for (unsigned x = 0; x < kWidth; x += 2) {
                    const unsigned sx0 = sxs[x], sx1 = sxs[x + 1];
                    const int g0 = lutG[(HC_PX(l0, sx0) + HC_PX(l1, sx0 + 1)) >> 1];
                    const int r0 = lutR[HC_PX(l0, sx0 + 1)];
                    const int b0 = lutB[HC_PX(l1, sx0)];
                    yr[x] = (uint8_t)((77 * r0 + 150 * g0 + 29 * b0 + 128) >> 8);
                    int cb = 128 + ((-43 * r0 - 85 * g0 + 128 * b0 + 128) >> 8);
                    int cr = 128 + ((128 * r0 - 107 * g0 - 21 * b0 + 128) >> 8);
                    uvr[x] = (uint8_t)(cb < 0 ? 0 : (cb > 255 ? 255 : cb));
                    uvr[x + 1] = (uint8_t)(cr < 0 ? 0 : (cr > 255 ? 255 : cr));
                    const int g1 = lutG[(HC_PX(l0, sx1) + HC_PX(l1, sx1 + 1)) >> 1];
                    const int r1 = lutR[HC_PX(l0, sx1 + 1)];
                    const int b1 = lutB[HC_PX(l1, sx1)];
                    yr[x + 1] = (uint8_t)((77 * r1 + 150 * g1 + 29 * b1 + 128) >> 8);
                }
            } else {
                for (unsigned x = 0; x < kWidth; ++x) {
                    const unsigned sx = sxs[x];
                    const int g = lutG[(HC_PX(l0, sx) + HC_PX(l1, sx + 1)) >> 1];
                    const int r = lutR[HC_PX(l0, sx + 1)];
                    const int b = lutB[HC_PX(l1, sx)];
                    yr[x] = (uint8_t)((77 * r + 150 * g + 29 * b + 128) >> 8);
                }
            }
        }
    } else {
        for (unsigned y = 0; y < kHeight; ++y) {
            const uint64_t sy = (top + y * rows / kHeight) & ~1ull;
            const uint8_t *l0 = raw + sy * _rawPitch, *l1 = l0 + _rawPitch;
            uint8_t *yr = yp + y * ys, *uvr = uvp + (y >> 1) * uvs;
            for (unsigned x = 0; x < kWidth; ++x) {
                const unsigned sx = sxs[x];
                const int g = lutG[(HC_PX(l0, sx) + HC_PX(l1, sx + 1)) >> 1];
                const int r = lutR[HC_PX(l0, sx + 1)];
                const int b = lutB[HC_PX(l1, sx)];
                yr[x] = (uint8_t)(16 + ((66 * r + 129 * g + 25 * b + 128) >> 8));
                if (!(y & 1) && !(x & 1)) {
                    uvr[x] = (uint8_t)(128 + ((-38 * r - 74 * g + 112 * b + 128) >> 8));
                    uvr[x + 1] = (uint8_t)(128 + ((112 * r - 94 * g - 18 * b + 128) >> 8));
                }
            }
        }
    }
    #undef HC_PX
    __asm__ volatile("dsb sy" ::: "memory");
    uint64_t stAfter[6] = {}; uint32_t na = 6;
    const bool overrun = (IOConnectCallScalarMethod(_connect, 1, NULL, 0, stAfter, &na) == KERN_SUCCESS && stAfter[0] >= seq0 + 2);
    const double ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6;
    uint64_t rawSum = 0;
    if (_camera % 30 == 0) {
        for (unsigned i = 0; i < 64; ++i) {
            rawSum += raw[(top + (i * rows / 64)) * _rawPitch + left + i * 32];
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (overrun) {
        ++_overruns;
        logf_("camera frame overrun #%llu (seq %llu->%llu, %.1f ms)", (unsigned long long)_overruns,
              (unsigned long long)seq0, (unsigned long long)stAfter[0], ms);
        return -1;
    }
    if (_camera++ % 30 == 0) logf_("camera frame %llu (seq %llu, buf %llu, rawSum %llu, gain %.2f, %.1f ms, ovr %llu)",
                                   (unsigned long long)_camera, (unsigned long long)seq0, (unsigned long long)st[1],
                                   (unsigned long long)rawSum, _gain, ms, (unsigned long long)_overruns);
    return 1;
}
- (void)emit {
    const NSUInteger idx = _activeFormatIndex < 2 ? _activeFormatIndex : 0;
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pools[idx], &buffer) != kCVReturnSuccess || !buffer) {
        if (_frame % 30 == 0) logf_("no pixel buffer");
        ++_frame; return;
    }
    int rc = [self fillFromCamera:buffer];
    if (rc < 0) { CVPixelBufferRelease(buffer); return; }
    if (rc == 0) [self fill:buffer];
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CMSampleTimingInfo timing = {CMTimeMake(1, kFps), CMTimeMake((int64_t)now, 1000000000), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, buffer, true, NULL, NULL, _descriptions[idx], &timing, &sample);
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
    _streaming = YES;
    dispatch_sync(_queue, ^{ [self openCamera]; });
    __weak HCStreamSource *weakSelf = self;
    if (_connect) {
        dispatch_async(_queue, ^{
            while (1) {
                HCStreamSource *strong = weakSelf;
                if (!strong || !strong->_streaming) break;
                @autoreleasepool { [strong emit]; }
            }
        });
    } else {
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / kFps, NSEC_PER_MSEC);
        dispatch_source_set_event_handler(_timer, ^{ [weakSelf emit]; });
        dispatch_resume(_timer);
    }
    return YES;
}
- (BOOL)stopStreamAndReturnError:(NSError **)outError {
    logf_("stop stream after %llu frames", (unsigned long long)_frame);
    _streaming = NO;
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    dispatch_sync(_queue, ^{ [self closeCamera]; });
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
        // Keep houjicamd dirty and raise its 6 MB default jetsam cap to 128 MB so mapping the two 16 MiB frame buffers
        // and CVPixelBufferPool never causes jetsam to kill the CMIO extension between camera sessions.
        gDaemonTx = os_transaction_create("org.unixnu.houjicam.daemon");
        int mrc = memorystatus_control(kMemorystatusCmdSetJetsamTaskLimit, getpid(), 128, NULL, 0);
        logf_("houjicamd starting (pid %d, jetsam 128 MB rc=%d, tx=%p)", getpid(), mrc, gDaemonTx);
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
