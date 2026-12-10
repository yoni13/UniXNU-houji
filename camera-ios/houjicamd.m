// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamd: the houji cameras as CoreMediaIO extension devices for iOS 27.
// Publishes two CMIOExtensionDevices:
//   - "Houji Back Camera"  (switches dynamically across cell 2 ultra-wide S5KJN1, cell 0 wide OVX9000, cell 3 tele S5KJN1 by zoom)
//   - "Houji Front Camera" (cell 1 front OV32B40)
// Output: native 4:3 1280x960 420f/420v at 30 fps using write-combined IOSurfaces (kIOSurfaceMapWriteCombineCache = 4 << 8) so
// Adreno GPU never reads stale 64-byte CPU cache lines. Log: /private/var/tmp/houjicamd.log.
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMediaIO/CMIOExtension.h>
#include <mach/mach_time.h>
#include <mach/mach.h>
#include <math.h>
#include <notify.h>
#include <objc/message.h>
#include <stdarg.h>
#include <stdio.h>
#include <unistd.h>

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
kern_return_t IOConnectCallMethod(mach_port_t connection, uint32_t selector, const uint64_t *input, uint32_t inputCnt,
                                  const void *inputStruct, size_t inputStructCnt, uint64_t *output, uint32_t *outputCnt,
                                  void *outputStruct, size_t *outputStructCnt);
kern_return_t IOConnectMapMemory64(io_connect_t connect, uint32_t memoryType, task_port_t intoTask, mach_vm_address_t *atAddress,
                                   mach_vm_size_t *ofSize, uint32_t options);
kern_return_t IOConnectUnmapMemory64(io_connect_t connect, uint32_t memoryType, task_port_t fromTask, mach_vm_address_t atAddress);
enum { kHCAnywhere = 1 };
FOUNDATION_EXTERN CMIOExtensionProperty const CMIOExtensionPropertyDeviceManufacturer;

extern void *os_transaction_create(const char *description);
extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
enum { kMemorystatusCmdSetJetsamTaskLimit = 6 };
static void *gDaemonTx;

static int gZoomToken = -1;

typedef struct {
    unsigned cell, width, height;
    uint64_t stride;
    unsigned i2cAddr, flags, settle;
    int bayer;   // 0=GRBG (S5KJN1), 1=BGGR (OV), 2=RGGB, 3=GBRG
    const char *name;
} HCCellCfg;

static const HCCellCfg kCellCfg[4] = {
    {0, 4096, 3072, 7168, 0x10, 5u, 32, 2, "wide"},       // OVX9000 C-PHY 19.2 MHz (3.0 Gsps, RAW14 DT=0x2d, RGGB)
    {1, 3264, 2448, 4080, 0x10, 0u, 29, 1, "front"},      // OV32B40 D-PHY 19.2 MHz
    {2, 4080, 3072, 5104, 0x3d, 2u, 29, 0, "ultra-wide"}, // S5KJN1  D-PHY 24 MHz
    {3, 4080, 3072, 5104, 0x2d, 2u, 29, 0, "tele"},       // S5KJN1  D-PHY 24 MHz
};

static FILE *gLog;
static void logf_(const char *fmt, ...) {
    if (!gLog) gLog = fopen("/private/var/tmp/houjicamd.log", "a");
    if (!gLog) return;
    va_list ap; va_start(ap, fmt);
    fprintf(gLog, "%.3f ", CFAbsoluteTimeGetCurrent()); vfprintf(gLog, fmt, ap); fputc('\n', gLog); fflush(gLog);
    va_end(ap);
}

static void openZoomNotify(void) {
    if (gZoomToken < 0) notify_register_check("org.unixnu.houjicam.zoom", &gZoomToken);
}

static float readRequestedZoom(void) {
    if (gZoomToken < 0) openZoomNotify();
    if (gZoomToken >= 0) {
        uint64_t v = 0;
        if (notify_get_state(gZoomToken, &v) == NOTIFY_STATUS_OK && v >= 100 && v <= 100000) {
            return (float)v / 1000.0f;
        }
    }
    return 1.0f;
}

enum { kWidth = 1280, kHeight = 960, kFps = 30 };

@interface HCStreamSource : NSObject <CMIOExtensionStreamSource>
@property(nonatomic, strong) CMIOExtensionStream *stream;
@property(nonatomic) BOOL isFront;
@end
@interface HCDeviceSource : NSObject <CMIOExtensionDeviceSource>
@property(nonatomic, strong) CMIOExtensionDevice *device;
@property(nonatomic, strong) HCStreamSource *streamSource;
@property(nonatomic, copy) NSString *modelName;
@end
@interface HCProviderSource : NSObject <CMIOExtensionProviderSource>
@property(nonatomic, strong) CMIOExtensionProvider *provider;
@property(nonatomic, strong) NSMutableArray<HCDeviceSource *> *deviceSources;
@end

@implementation HCStreamSource {
    NSArray<CMIOExtensionStreamFormat *> *_formats;
    CMVideoFormatDescriptionRef _descriptions[2];
    CVPixelBufferPoolRef _pools[2];
    NSUInteger _activeFormatIndex;
    dispatch_source_t _timer;
    dispatch_queue_t _queue;
    uint64_t _frame;
    io_connect_t _connect;
    mach_vm_address_t _raw[2];
    uint64_t _rawWidth, _rawHeight, _rawPitch, _lastSeq, _camera, _overruns;
    unsigned _activeCell;
    int _activeBayer;
    BOOL _wideFailed;
    unsigned _noFramePolls;
    volatile BOOL _streaming;
    uint16_t _sxs[kWidth];
    uint8_t _gamma[1025];
    float _gain, _rGain, _bGain, _lastCropZoom;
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
    logf_("stream[%s] properties asked: %s", _isFront ? "front" : "back",
          [[properties allObjects] componentsJoinedByString:@","].UTF8String);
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
            logf_("stream[%s] set activeFormatIndex -> %lu", _isFront ? "front" : "back", (unsigned long)_activeFormatIndex);
        }
    }
    return YES;
}
- (BOOL)authorizedToStartStreamForClient:(CMIOExtensionClient *)client {
    logf_("stream[%s] authorize client pid %d", _isFront ? "front" : "back", client.pid);
    return YES;
}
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
    __asm__ volatile("dsb sy" ::: "memory");
    CVPixelBufferUnlockBaseAddress(buffer, 0);
}
- (unsigned)desiredCell {
    if (_isFront) return 1;
    float z = readRequestedZoom();
    if (z < 0.85f) return 2;             // ultra-wide (0.6x S5KJN1)
    if (z >= 1.8f) return 3;             // tele (3.2x S5KJN1)
    return _wideFailed ? 2 : 0;          // wide (1x OVX9000 C-PHY RAW14), fallback to ultra-wide
}
- (void)openCameraCell:(unsigned)cell {
    if (cell >= 4) cell = 3;
    const HCCellCfg *cfg = &kCellCfg[cell];
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("HoujiCameraFrames"));
    if (!service) { logf_("no HoujiCameraFrames service"); return; }
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &_connect);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) { logf_("HoujiCameraFrames open: 0x%x", kr); _connect = 0; return; }
    uint64_t in[7] = {cfg->cell, cfg->width, cfg->height, cfg->stride, cfg->i2cAddr, cfg->flags, cfg->settle};
    uint64_t out[4] = {}; uint32_t n = 4;
    // Retry on kIOReturnBusy (0xe00002d5): previous stopStream may still be finishing teardown.
    for (int attempt = 0; attempt < 200; ++attempt) {
        n = 4;
        kr = IOConnectCallScalarMethod(_connect, 4, in, 7, out, &n);
        if (kr != (kern_return_t)0xe00002d5) break;
        usleep(5000);
    }
    if (kr != KERN_SUCCESS) { logf_("HoujiCameraFrames start cell %u (%s): 0x%x", cell, cfg->name, kr); IOServiceClose(_connect); _connect = 0; return; }
    _rawWidth = out[0]; _rawHeight = out[1]; _rawPitch = out[2];
    _activeCell = cell;
    _activeBayer = cfg->bayer;
    _noFramePolls = 0;
    for (uint32_t i = 0; i < 2; ++i) {
        mach_vm_size_t size = 0;
        kr = IOConnectMapMemory64(_connect, i, mach_task_self(), &_raw[i], &size, kHCAnywhere);
        if (kr != KERN_SUCCESS) { logf_("HoujiCameraFrames map %u: 0x%x", i, kr); [self closeCamera]; return; }
    }
    _lastSeq = 0;
    _overruns = 0;
    _gain = 0.0f;
    _lastCropZoom = 0.0f;
    const uint64_t left = 16, usableW = _rawWidth > 32 ? (_rawWidth - 32) : _rawWidth;
    for (unsigned x = 0; x < kWidth; ++x) _sxs[x] = (uint16_t)((left + x * usableW / kWidth) & ~1u);
    logf_("stream[%s] started cell %u (%s) %llux%llu pitch %llu", _isFront ? "front" : "back",
          cell, cfg->name, (unsigned long long)_rawWidth, (unsigned long long)_rawHeight, (unsigned long long)_rawPitch);
}
- (void)closeCamera {
    if (!_connect) return;
    IOConnectCallScalarMethod(_connect, 2, NULL, 0, NULL, NULL);
    for (uint32_t i = 0; i < 2; ++i) if (_raw[i]) { IOConnectUnmapMemory64(_connect, i, mach_task_self(), _raw[i]); _raw[i] = 0; }
    IOServiceClose(_connect);
    _connect = 0;
    logf_("stream[%s] closed cell %u after %llu camera frames", _isFront ? "front" : "back", _activeCell, (unsigned long long)_camera);
}
// The newest kernel frame into the 420f/420v buffer: 1 = filled, 0 = no frame yet, -1 = torn (skip).
- (int)fillFromCamera:(CVPixelBufferRef)buffer {
    if (!_connect) return 0;
    if (!_isFront) {
        unsigned want = [self desiredCell];
        if (want != _activeCell) {
            logf_("zoom switch cell %u -> %u (zoom=%.2f)", _activeCell, want, readRequestedZoom());
            [self closeCamera];
            [self openCameraCell:want];
            if (!_connect) return 0;
        }
    }
    uint64_t st[6] = {}; uint32_t n = 6;
    for (int wait = 0; wait < 40 && _streaming; ++wait) {
        n = 6;
        if (IOConnectCallScalarMethod(_connect, 1, NULL, 0, st, &n) != KERN_SUCCESS) return 0;
        if (st[0] && st[0] != _lastSeq && st[1] <= 1 && _raw[st[1]]) break;
        usleep(1000);
    }
    if (!st[0] || st[1] > 1 || !_raw[st[1]]) {
        if (++_noFramePolls == 150 && _activeCell == 0 && !_isFront) {
            logf_("wide cell 0 produced no frames; falling back to ultra-wide cell 2");
            _wideFailed = YES;
            [self closeCamera];
            [self openCameraCell:2];
        }
        return 0;
    }
    _noFramePolls = 0;
    const uint64_t seq0 = st[0];
    _lastSeq = seq0;
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint8_t *raw = (const uint8_t *)_raw[st[1]];
    // Native 4:3 crop with real-time digital zoom between physical lenses (0.6x UW, 1.0x Wide, 2.0x Tele).
    const float baseZoom = _isFront ? 1.0f : (_activeCell == 2 ? 0.6f : (_activeCell == 3 ? 2.0f : 1.0f));
    float relZoom = _isFront ? 1.0f : (readRequestedZoom() / baseZoom);
    if (relZoom < 1.0f) relZoom = 1.0f;
    if (relZoom > 4.0f) relZoom = 4.0f;
    const uint64_t baseUsableW = _rawWidth > 32 ? (_rawWidth - 32) : _rawWidth;
    uint64_t usableW = ((uint64_t)((float)baseUsableW / relZoom)) & ~3ull;
    if (usableW < 640) usableW = 640;
    const uint64_t left = ((_rawWidth - usableW) / 2) & ~1ull;
    if (fabsf(relZoom - _lastCropZoom) > 0.005f) {
        _lastCropZoom = relZoom;
        for (unsigned x = 0; x < kWidth; ++x) _sxs[x] = (uint16_t)((left + x * usableW / kWidth) & ~1u);
    }
    uint64_t rows = usableW * kHeight / kWidth;
    if (rows > _rawHeight) rows = _rawHeight;
    const uint64_t top = ((_rawHeight - rows) / 2) & ~1ull;
    const unsigned grp = (_activeCell == 0) ? 7u : 5u;   // MIPI RAW14 = 7 bytes/4px, RAW10 = 5 bytes/4px (top 8 bits in bytes 0..3)
    #define HC_PX(line, x) ((line)[((x) >> 2) * grp + ((x) & 3)])
    // Bayer 2x2 quad decode: bayer==0 GRBG (S5KJN1), bayer==1 BGGR (OV).
    const int bayer = _activeBayer;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *yp = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), *uvp = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
    const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), uvs = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    const uint16_t *sxs = _sxs;
    if (_gain < 1.0f) { _gain = 4.0f; _rGain = 1.35f; _bGain = 1.45f; }
    uint64_t sumR = 0, sumG = 0, sumB = 0;
    unsigned samples = 0;
    for (unsigned gy = 1; gy < 18; ++gy) {
        const uint64_t sy = (top + (gy * rows / 18)) & ~1ull;
        const uint8_t *l0 = raw + sy * _rawPitch, *l1 = l0 + _rawPitch;
        for (unsigned gx = 1; gx < 32; ++gx) {
            const unsigned sx = sxs[gx * kWidth / 32];
            int p00 = HC_PX(l0, sx), p01 = HC_PX(l0, sx + 1), p10 = HC_PX(l1, sx), p11 = HC_PX(l1, sx + 1);
            int r, g, b;
            if (bayer == 0)      { g = ((p00 + p11) >> 1) - 16; r = p01 - 16; b = p10 - 16; }
            else if (bayer == 1) { b = p00 - 16; g = ((p01 + p10) >> 1) - 16; r = p11 - 16; }
            else                 { r = p00 - 16; g = ((p01 + p10) >> 1) - 16; b = p11 - 16; }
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
    const BOOL flip180 = (_activeCell == 1);   // Front OV32B40 roll=270 vs rear roll=90
    const uint64_t pitch = _rawPitch;
    // 4-way parallel demosaic across performance cores (~6-8 ms for 1280x960, eliminating 2-buffer overruns).
    dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t band) {
        const unsigned y0 = (unsigned)(band * (kHeight / 4));
        const unsigned y1 = y0 + (kHeight / 4);
        if (fullRange) {
            for (unsigned y = y0; y < y1; ++y) {
                const unsigned fy = flip180 ? (kHeight - 1 - y) : y;
                const uint64_t sy = (top + fy * rows / kHeight) & ~1ull;
                const uint8_t *l0 = raw + sy * pitch, *l1 = l0 + pitch;
                uint32_t *yr4 = (uint32_t *)(yp + y * ys);
                if (!(y & 1)) {
                    uint32_t *uvr4 = (uint32_t *)(uvp + (y >> 1) * uvs);
                    for (unsigned x = 0; x < kWidth; x += 4) {
                        uint8_t yv[4], uvv[4];
                        for (unsigned k = 0; k < 4; ++k) {
                            const unsigned fx = flip180 ? (kWidth - 1 - (x + k)) : (x + k);
                            const unsigned sx = sxs[fx];
                            int r, g, b;
                            if (bayer == 0)      { g = lutG[(HC_PX(l0, sx) + HC_PX(l1, sx + 1)) >> 1]; r = lutR[HC_PX(l0, sx + 1)]; b = lutB[HC_PX(l1, sx)]; }
                            else if (bayer == 1) { b = lutB[HC_PX(l0, sx)]; g = lutG[(HC_PX(l0, sx + 1) + HC_PX(l1, sx)) >> 1]; r = lutR[HC_PX(l1, sx + 1)]; }
                            else                 { r = lutR[HC_PX(l0, sx)]; g = lutG[(HC_PX(l0, sx + 1) + HC_PX(l1, sx)) >> 1]; b = lutB[HC_PX(l1, sx + 1)]; }
                            yv[k] = (uint8_t)((77 * r + 150 * g + 29 * b + 128) >> 8);
                            if (!(k & 1)) {
                                int cb = 128 + ((-43 * r - 85 * g + 128 * b + 128) >> 8);
                                int cr = 128 + ((128 * r - 107 * g - 21 * b + 128) >> 8);
                                uvv[k]     = (uint8_t)(cb < 0 ? 0 : (cb > 255 ? 255 : cb));
                                uvv[k + 1] = (uint8_t)(cr < 0 ? 0 : (cr > 255 ? 255 : cr));
                            }
                        }
                        yr4[x >> 2] = (uint32_t)yv[0] | ((uint32_t)yv[1] << 8) | ((uint32_t)yv[2] << 16) | ((uint32_t)yv[3] << 24);
                        uvr4[x >> 2] = (uint32_t)uvv[0] | ((uint32_t)uvv[1] << 8) | ((uint32_t)uvv[2] << 16) | ((uint32_t)uvv[3] << 24);
                    }
                } else {
                    for (unsigned x = 0; x < kWidth; x += 4) {
                        uint8_t yv[4];
                        for (unsigned k = 0; k < 4; ++k) {
                            const unsigned fx = flip180 ? (kWidth - 1 - (x + k)) : (x + k);
                            const unsigned sx = sxs[fx];
                            int r, g, b;
                            if (bayer == 0)      { g = lutG[(HC_PX(l0, sx) + HC_PX(l1, sx + 1)) >> 1]; r = lutR[HC_PX(l0, sx + 1)]; b = lutB[HC_PX(l1, sx)]; }
                            else if (bayer == 1) { b = lutB[HC_PX(l0, sx)]; g = lutG[(HC_PX(l0, sx + 1) + HC_PX(l1, sx)) >> 1]; r = lutR[HC_PX(l1, sx + 1)]; }
                            else                 { r = lutR[HC_PX(l0, sx)]; g = lutG[(HC_PX(l0, sx + 1) + HC_PX(l1, sx)) >> 1]; b = lutB[HC_PX(l1, sx + 1)]; }
                            yv[k] = (uint8_t)((77 * r + 150 * g + 29 * b + 128) >> 8);
                        }
                        yr4[x >> 2] = (uint32_t)yv[0] | ((uint32_t)yv[1] << 8) | ((uint32_t)yv[2] << 16) | ((uint32_t)yv[3] << 24);
                    }
                }
            }
        } else {
            for (unsigned y = y0; y < y1; ++y) {
                const unsigned fy = flip180 ? (kHeight - 1 - y) : y;
                const uint64_t sy = (top + fy * rows / kHeight) & ~1ull;
                const uint8_t *l0 = raw + sy * pitch, *l1 = l0 + pitch;
                uint8_t *yr = yp + y * ys, *uvr = uvp + (y >> 1) * uvs;
                for (unsigned x = 0; x < kWidth; ++x) {
                    const unsigned fx = flip180 ? (kWidth - 1 - x) : x;
                    const unsigned sx = sxs[fx];
                    int r, g, b;
                    if (bayer == 0)      { g = lutG[(HC_PX(l0, sx) + HC_PX(l1, sx + 1)) >> 1]; r = lutR[HC_PX(l0, sx + 1)]; b = lutB[HC_PX(l1, sx)]; }
                    else if (bayer == 1) { b = lutB[HC_PX(l0, sx)]; g = lutG[(HC_PX(l0, sx + 1) + HC_PX(l1, sx)) >> 1]; r = lutR[HC_PX(l1, sx + 1)]; }
                    else                 { r = lutR[HC_PX(l0, sx)]; g = lutG[(HC_PX(l0, sx + 1) + HC_PX(l1, sx)) >> 1]; b = lutB[HC_PX(l1, sx + 1)]; }
                    yr[x] = (uint8_t)(16 + ((66 * r + 129 * g + 25 * b + 128) >> 8));
                    if (!(y & 1) && !(x & 1)) {
                        uvr[x] = (uint8_t)(128 + ((-38 * r - 74 * g + 112 * b + 128) >> 8));
                        uvr[x + 1] = (uint8_t)(128 + ((112 * r - 94 * g - 18 * b + 128) >> 8));
                    }
                }
            }
        }
    });
    #undef HC_PX
    __asm__ volatile("dsb sy" ::: "memory");
    uint64_t stAfter[6] = {}; uint32_t na = 6;
    const bool overrun = (IOConnectCallScalarMethod(_connect, 1, NULL, 0, stAfter, &na) == KERN_SUCCESS && stAfter[0] >= seq0 + 2);
    const double ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6;
    uint64_t rawSum = 0;
    if (_camera % 30 == 0) {
        for (unsigned i = 0; i < 64; ++i) rawSum += raw[(top + (i * rows / 64)) * _rawPitch + left + i * 32];
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (overrun) ++_overruns;
    if (_camera++ % 30 == 0) logf_("camera[%s] cell %u frame %llu (seq %llu, buf %llu, rawSum %llu, gain %.2f, %.1f ms, ovr %llu)",
                                   _isFront ? "front" : "back", _activeCell, (unsigned long long)_camera,
                                   (unsigned long long)seq0, (unsigned long long)st[1], (unsigned long long)rawSum,
                                   _gain, ms, (unsigned long long)_overruns);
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
    if (rc < 0 || (rc == 0 && _connect)) { CVPixelBufferRelease(buffer); return; }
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
    logf_("stream[%s] start", _isFront ? "front" : "back");
    _streaming = YES;
    _wideFailed = NO;
    unsigned cell = [self desiredCell];
    __weak HCStreamSource *weakSelf = self;
    dispatch_async(_queue, ^{
        HCStreamSource *strong = weakSelf;
        if (!strong || !strong->_streaming) return;
        [strong openCameraCell:cell];
        if (strong->_connect) {
            while (1) {
                HCStreamSource *s = weakSelf;
                if (!s || !s->_streaming) break;
                @autoreleasepool { [s emit]; }
            }
        } else {
            strong->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, strong->_queue);
            dispatch_source_set_timer(strong->_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / kFps, NSEC_PER_MSEC);
            dispatch_source_set_event_handler(strong->_timer, ^{ [weakSelf emit]; });
            dispatch_resume(strong->_timer);
        }
    });
    return YES;
}
- (BOOL)stopStreamAndReturnError:(NSError **)outError {
    logf_("stream[%s] stop after %llu frames", _isFront ? "front" : "back", (unsigned long long)_frame);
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
- (CMIOExtensionDeviceProperties *)devicePropertiesForProperties:(NSSet<CMIOExtensionProperty> *)properties error:(NSError **)outError {
    CMIOExtensionDeviceProperties *p = [CMIOExtensionDeviceProperties devicePropertiesWithDictionary:@{}];
    if ([properties containsObject:CMIOExtensionPropertyDeviceModel]) p.model = self.modelName ?: @"houji camera";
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
    CMIOExtensionProviderProperties *p = [CMIOExtensionProviderProperties providerPropertiesWithDictionary:@{}];
    if ([properties containsObject:CMIOExtensionPropertyProviderName]) p.name = @"Houji Camera";
    if ([properties containsObject:CMIOExtensionPropertyProviderManufacturer]) p.manufacturer = @"Xiaomi";
    return p;
}
- (BOOL)setProviderProperties:(CMIOExtensionProviderProperties *)providerProperties error:(NSError **)outError { return YES; }
@end

static void loadSensorTable(io_connect_t conn, uint64_t cell, const char *path) {
    NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (!data || data.length < 8 || (data.length % 8) != 0) {
        logf_("sensor table %s missing or invalid (len %lu)", path, (unsigned long)data.length);
        return;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    const size_t total = data.length;
    const size_t chunk = 400 * 8;
    uint64_t loaded = 0;
    for (size_t off = 0; off < total; off += chunk) {
        size_t n = (total - off < chunk) ? (total - off) : chunk;
        uint64_t in[2] = {cell, off == 0 ? 1ull : 0ull};
        uint64_t out[1] = {}; uint32_t outCnt = 1;
        kern_return_t kr = IOConnectCallMethod(conn, 3, in, 2, bytes + off, n, out, &outCnt, NULL, NULL);
        if (kr != KERN_SUCCESS) { logf_("loadTable cell %llu off %zu failed: 0x%x", (unsigned long long)cell, off, kr); return; }
        loaded = out[0];
    }
    logf_("loaded sensor table cell %llu from %s (%llu regs)", (unsigned long long)cell, path, (unsigned long long)loaded);
}

static void loadAllSensorTables(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("HoujiCameraFrames"));
    if (!service) { logf_("loadAllSensorTables: no HoujiCameraFrames service"); return; }
    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) { logf_("loadAllSensorTables: open 0x%x", kr); return; }
    loadSensorTable(conn, 0, "/private/var/ngpu/camera/ovx9000_wide.bin");
    loadSensorTable(conn, 1, "/private/var/ngpu/camera/ov32b40_front.bin");
    IOServiceClose(conn);
}

static void addCameraDevice(HCProviderSource *providerSource, NSString *name, NSString *model, NSString *devUUID, NSString *streamUUID, BOOL isFront) {
    HCDeviceSource *deviceSource = [HCDeviceSource new];
    deviceSource.modelName = model;
    CMIOExtensionDevice *device = [CMIOExtensionDevice deviceWithLocalizedName:name
                                                                      deviceID:[[NSUUID alloc] initWithUUIDString:devUUID]
                                                                legacyDeviceID:nil source:deviceSource];
    deviceSource.device = device;
    HCStreamSource *streamSource = [HCStreamSource new];
    streamSource.isFront = isFront;
    CMIOExtensionStream *stream = [CMIOExtensionStream streamWithLocalizedName:[name stringByAppendingString:@" video"]
                                                                      streamID:[[NSUUID alloc] initWithUUIDString:streamUUID]
                                                                     direction:CMIOExtensionStreamDirectionSource
                                                                     clockType:CMIOExtensionStreamClockTypeHostTime
                                                                        source:streamSource];
    streamSource.stream = stream;
    deviceSource.streamSource = streamSource;
    [providerSource.deviceSources addObject:deviceSource];
    NSError *error = nil;
    if (![device addStream:stream error:&error]) logf_("addStream(%s) failed: %s", name.UTF8String, error.description.UTF8String);
    if (![providerSource.provider addDevice:device error:&error]) logf_("addDevice(%s) failed: %s", name.UTF8String, error.description.UTF8String);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        gDaemonTx = os_transaction_create("org.unixnu.houjicam.daemon");
        int mrc = memorystatus_control(kMemorystatusCmdSetJetsamTaskLimit, getpid(), 128, NULL, 0);
        logf_("houjicamd starting (pid %d, jetsam 128 MB rc=%d, tx=%p)", getpid(), mrc, gDaemonTx);
        loadAllSensorTables();
        openZoomNotify();
        HCProviderSource *providerSource = [HCProviderSource new];
        providerSource.deviceSources = [NSMutableArray array];
        CMIOExtensionProvider *provider = [CMIOExtensionProvider providerWithSource:providerSource clientQueue:nil];
        providerSource.provider = provider;
        addCameraDevice(providerSource, @"Houji Back Camera", @"houji back",
                        @"6B6F7568-6A69-4361-6D65-72614261636B", @"6B6F7568-6A69-5374-7265-616D30303031", NO);
        addCameraDevice(providerSource, @"Houji Front Camera", @"houji front",
                        @"6B6F7568-6A69-4361-6D65-726146726F6E", @"6B6F7568-6A69-5374-7265-616D30303032", YES);
        logf_("starting service (Back + Front)");
        [CMIOExtensionProvider startServiceWithProvider:provider];
        logf_("service started; running");
        CFRunLoopRun();
    }
    return 0;
}
