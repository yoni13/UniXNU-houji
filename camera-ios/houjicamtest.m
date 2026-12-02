// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamtest: the AVFoundation side of the houji camera check. Lists the capture devices iOS offers (built-in and external),
// opens the one named "Houji Camera" (houjicamd's CoreMediaIO extension device), or else the first one, in an AVCaptureSession
// with a video data output, and logs how many frames arrive, their size and format, and the luma at a few points, for 20 s.
// Log: /private/var/tmp/houjicamtest.log.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdarg.h>
#include <stdio.h>

static FILE *gLog;
static void logf_(const char *fmt, ...) {
    if (!gLog) gLog = fopen("/private/var/tmp/houjicamtest.log", "a");
    if (!gLog) return;
    va_list ap; va_start(ap, fmt);
    fprintf(gLog, "%.3f ", CFAbsoluteTimeGetCurrent()); vfprintf(gLog, fmt, ap); fputc('\n', gLog); fflush(gLog);
    va_end(ap);
}

@interface HCTSink : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(atomic) unsigned frames;
@end
@implementation HCTSink
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    const unsigned n = ++self.frames;
    if (n != 1 && n % 30) return;
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!buffer) { logf_("frame %u without an image buffer", n); return; }
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    const size_t w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer);
    const OSType f = CVPixelBufferGetPixelFormatType(buffer);
    uint8_t *y = CVPixelBufferIsPlanar(buffer) ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer);
    const size_t stride = CVPixelBufferIsPlanar(buffer) ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer);
    unsigned s[4] = {0};
    if (y) for (unsigned i = 0; i < 4; ++i) s[i] = y[(h / 2) * stride + (w * (2 * i + 1) / 8) * (CVPixelBufferIsPlanar(buffer) ? 1 : 4)];
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    logf_("frame %u: %zux%zu format %c%c%c%c, samples %u %u %u %u", n, w, h, (char)(f >> 24), (char)(f >> 16), (char)(f >> 8), (char)f,
          s[0], s[1], s[2], s[3]);
}
@end

// Core Image's reflection of a Metal library kernel (CIKernelReflection::reflect reads -arguments and -returnType of the function): what
// the system device's functions answer, and what Metal's own library of the same data (the base _MTLDevice's newLibraryWithData:error:)
// answers. cameracaptured's prewarm trapped where the two reflections disagree.
static void reflectionCheck(void) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    NSString *path = @"/System/Library/Frameworks/CoreImage.framework/ci_filters.metallib";
    NSData *bytes = [NSData dataWithContentsOfFile:path];
    logf_("reflection: device %s, %s %lu bytes", object_getClassName(device), path.lastPathComponent.UTF8String, (unsigned long)bytes.length);
    if (!device || !bytes) return;
    dispatch_data_t data = dispatch_data_create(bytes.bytes, bytes.length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithData:data error:&error];
    SEL externs = sel_registerName("externFunctionNames"), arguments = sel_registerName("arguments"), returnType = sel_registerName("returnType");
    NSArray *names = [(id)library respondsToSelector:externs] ? ((NSArray *(*)(id, SEL))objc_msgSend)(library, externs) : library.functionNames;
    logf_("reflection: library %s (%s), %lu names", object_getClassName(library), error.description.UTF8String ?: "-", (unsigned long)names.count);
    IMP base = class_getMethodImplementation(objc_getClass("_MTLDevice"), @selector(newLibraryWithData:error:));
    id apple = nil;
    @try { apple = ((id (*)(id, SEL, dispatch_data_t, NSError **))base)(device, @selector(newLibraryWithData:error:), data, &error); }
    @catch (NSException *e) { logf_("reflection: Metal's library threw %s", e.reason.UTF8String); }
    logf_("reflection: Metal's library %s (%s)", object_getClassName(apple), apple ? "-" : error.description.UTF8String);
    for (NSString *name in [names subarrayWithRange:NSMakeRange(0, MIN(names.count, (NSUInteger)3))]) {
        for (int which = 0; which < 2; ++which) {
            id<MTLLibrary> from = which ? apple : library;
            id function = nil;
            @try { function = [from newFunctionWithName:name]; } @catch (NSException *e) { logf_("  %s threw %s", name.UTF8String, e.reason.UTF8String); }
            NSArray *args = nil; id ret = nil;
            @try {
                args = [function respondsToSelector:arguments] ? ((NSArray *(*)(id, SEL))objc_msgSend)(function, arguments) : nil;
                ret = [function respondsToSelector:returnType] ? ((id (*)(id, SEL))objc_msgSend)(function, returnType) : nil;
            } @catch (NSException *e) { logf_("  %s reflection threw %s", name.UTF8String, e.reason.UTF8String); }
            logf_("  %s %s: %s type %ld, %lu arguments, return %s", which ? "Metal" : "device", name.UTF8String, object_getClassName(function),
                  function ? (long)[(id<MTLFunction>)function functionType] : -1L, (unsigned long)args.count,
                  [[ret description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String ?: "nil");
            for (id arg in args) logf_("    %s", [[arg description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
        }
        error = nil;
        CIKernel *kernel = [CIKernel kernelWithFunctionName:name fromMetalLibraryData:bytes error:&error];
        logf_("  CIKernel %s: %s (%s)", name.UTF8String, kernel ? "made" : "nil", error.description.UTF8String ?: "-");
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc > 1 && !strcmp(argv[1], "reflection")) { reflectionCheck(); return 0; }
        reflectionCheck();
        logf_("houjicamtest starting (pid %d), camera authorization %ld", getpid(),
              (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]);
        NSArray *types = @[AVCaptureDeviceTypeExternal, AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeBuiltInUltraWideCamera,
                           AVCaptureDeviceTypeBuiltInTelephotoCamera, AVCaptureDeviceTypeBuiltInDualCamera,
                           AVCaptureDeviceTypeBuiltInDualWideCamera, AVCaptureDeviceTypeBuiltInTripleCamera,
                           AVCaptureDeviceTypeContinuityCamera];
        AVCaptureDevice *chosen = nil;
        for (int attempt = 0; attempt < 20 && !chosen; ++attempt) {
            // houjicamd's device ID; AVFoundation names a CoreMediaIO extension device by it.
            for (NSString *uid in @[@"6B6F7568-6A69-4361-6D65-726154656C65", @"6b6f7568-6a69-4361-6d65-726154656c65"]) {
                AVCaptureDevice *d = [AVCaptureDevice deviceWithUniqueID:uid];
                logf_("attempt %d: deviceWithUniqueID %s -> %s (type %s)", attempt, uid.UTF8String, d ? d.localizedName.UTF8String : "nil",
                      d ? d.deviceType.UTF8String : "-");
                if (d && !chosen) chosen = d;
            }
            if (chosen) break;
            AVCaptureDeviceDiscoverySession *discovery =
                [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types mediaType:AVMediaTypeVideo
                                                                        position:AVCaptureDevicePositionUnspecified];
            logf_("attempt %d: %lu devices", attempt, (unsigned long)discovery.devices.count);
            for (AVCaptureDevice *d in discovery.devices) {
                logf_("  device %s (%s) type %s, model %s, manufacturer %s, position %ld, %lu formats", d.localizedName.UTF8String,
                      d.uniqueID.UTF8String, d.deviceType.UTF8String, d.modelID.UTF8String, d.manufacturer.UTF8String, (long)d.position,
                      (unsigned long)d.formats.count);
                if ([d.localizedName isEqualToString:@"Houji Camera"]) chosen = d;
            }
            // With no ISP cameras, cameracaptured publishes houjicamd's device as the default built-in one ("Back Camera").
            if (!chosen) chosen = discovery.devices.firstObject;
            if (!chosen) [NSThread sleepForTimeInterval:3];
        }
        if (!chosen) { logf_("no capture device"); return 1; }
        logf_("using %s (%s)", chosen.localizedName.UTF8String, chosen.uniqueID.UTF8String);
        for (AVCaptureDeviceFormat *f in chosen.formats) logf_("  format %s", f.description.UTF8String);
        NSError *error = nil;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:chosen error:&error];
        if (!input) { logf_("input failed: %s", error.description.UTF8String); return 1; }
        AVCaptureSession *session = [AVCaptureSession new];
        if (![session canAddInput:input]) { logf_("session refuses the input"); return 1; }
        [session addInput:input];
        AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
        HCTSink *sink = [HCTSink new];
        [output setSampleBufferDelegate:sink queue:dispatch_queue_create("houjicamtest.frames", DISPATCH_QUEUE_SERIAL)];
        if (![session canAddOutput:output]) { logf_("session refuses the output"); return 1; }
        [session addOutput:output];
        [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureSessionRuntimeErrorNotification object:session queue:nil
                                                      usingBlock:^(NSNotification *note) {
            logf_("runtime error: %s", [note.userInfo[AVCaptureSessionErrorKey] description].UTF8String);
        }];
        [session startRunning];
        logf_("session running: %d", session.isRunning);
        for (int i = 0; i < 20; ++i) { [NSThread sleepForTimeInterval:1]; }
        logf_("after 20 s: %u frames", sink.frames);
        [session stopRunning];
    }
    return 0;
}
