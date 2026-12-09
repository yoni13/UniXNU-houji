// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamtest: the AVFoundation side of the houji camera check. Lists the capture devices iOS offers (built-in and external),
// opens the one named "Houji Camera" (houjicamd's CoreMediaIO extension device), or else the first one, in an AVCaptureSession
// with a video data output, and logs how many frames arrive, their size and format, and the luma at a few points, for 20 s.
// Log: /private/var/tmp/houjicamtest.log.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <OSLog/OSLog.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdarg.h>
#include <unistd.h>
#include <stdio.h>
#include <dlfcn.h>
#include <errno.h>
#include <sys/resource.h>

int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t size);
static FILE *gLog;
static void logf_(const char *fmt, ...) {
    if (!gLog) gLog = fopen("/private/var/tmp/houjicamtest.log", "a");
    if (!gLog) return;
    va_list ap; va_start(ap, fmt);
    fprintf(gLog, "%.3f ", CFAbsoluteTimeGetCurrent()); vfprintf(gLog, fmt, ap); fputc('\n', gLog); fflush(gLog);
    va_end(ap);
}

// cameracaptured's jetsam state, every 5 s: it died every ~30 s on crossing 150 MB (houji root590), the InactiveHardMemoryLimit of
// com.apple.jetsamproperties.D93.plist (ActiveSoft 4310 MB), so it counted as inactive while a session ran. Logged: the priority band,
// the memorystatus state (0x8 dirty-tracked, 0x10 idle exit, 0x20 dirty, 0x40 priority assertion), the current limit, the active and
// inactive limits (attr 1 = fatal), the dirty flags and the footprint. Then, as a test-harness stand-in until the inactive state is
// explained, each new cameracaptured gets an inactive limit of 1536 MB (fatal), so its graph can be built and the stream started.
typedef struct { int32_t pid, priority; uint64_t userData; int32_t limit; uint32_t state; } HCTPriorityEntry;
typedef struct { int32_t active; uint32_t activeAttr; int32_t inactive; uint32_t inactiveAttr; } HCTMemlimits;
static void watchCameracaptured(void) {
    static int (*procName)(int, void *, uint32_t);
    static int (*procRusage)(int, int, void *);
    static int (*procGetDirty)(int, uint32_t *);
    if (!procName) {
        procName = (int (*)(int, void *, uint32_t))dlsym(RTLD_DEFAULT, "proc_name");
        procRusage = (int (*)(int, int, void *))dlsym(RTLD_DEFAULT, "proc_pid_rusage");
        procGetDirty = (int (*)(int, uint32_t *))dlsym(RTLD_DEFAULT, "proc_get_dirty");
    }
    static HCTPriorityEntry entries[2048];   // memorystatus_control refuses buffers over 64 KiB (MEMORYSTATUS_BUFFERSIZE_MAX; root591 EINVAL)
    const int bytes = memorystatus_control(1, 0, 0, entries, sizeof entries);   // MEMORYSTATUS_CMD_GET_PRIORITY_LIST
    if (bytes <= 0) { logf_("jetsam: priority list %d (errno %d)", bytes, errno); return; }
    for (int i = 0; i < bytes / (int)sizeof(HCTPriorityEntry); ++i) {
        char name[64] = "";
        if (!procName || procName(entries[i].pid, name, sizeof name) <= 0 || strcmp(name, "cameracaptured")) continue;
        const int pid = entries[i].pid;
        HCTMemlimits limits = {0};
        const int got = memorystatus_control(8, pid, 0, &limits, sizeof limits);   // MEMORYSTATUS_CMD_GET_MEMLIMIT_PROPERTIES
        uint32_t dirty = 0;
        const int dirtyResult = procGetDirty ? procGetDirty(pid, &dirty) : -2;
        struct rusage_info_v0 usage = {0};
        const int usageResult = procRusage ? procRusage(pid, RUSAGE_INFO_V0, &usage) : -2;
        logf_("jetsam: cameracaptured %d band %d state 0x%x limit %d MB, active %d/%u inactive %d/%u (%d), dirty 0x%x (%d), footprint %llu MB (%d)",
              pid, entries[i].priority, entries[i].state, entries[i].limit, limits.active, limits.activeAttr, limits.inactive,
              limits.inactiveAttr, got, dirty, dirtyResult, (unsigned long long)(usage.ri_phys_footprint >> 20), usageResult);
    }
}

@interface HCTSink : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate>
@property(atomic) unsigned frames;
@property(atomic) BOOL photoDone;
@property(atomic) unsigned photoBytes;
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
- (void)captureOutput:(AVCapturePhotoOutput *)output willBeginCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)resolvedSettings {
    logf_("photo willBeginCapture: %dx%d", resolvedSettings.photoDimensions.width, resolvedSettings.photoDimensions.height);
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:(NSError *)error {
    NSData *data = photo ? [photo fileDataRepresentation] : nil;
    self.photoBytes = (unsigned)data.length;
    self.photoDone = YES;
    CMVideoDimensions dims = photo.resolvedSettings.photoDimensions;
    logf_("photo captured: %dx%d, %u bytes, error %s", dims.width, dims.height, self.photoBytes, error ? error.description.UTF8String : "none");
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)resolvedSettings error:(NSError *)error {
    logf_("photo didFinishCapture: error %s", error ? error.description.UTF8String : "none");
    self.photoDone = YES;
}
@end

// Core Image's reflection of a Metal library kernel (CIKernelReflection::reflect reads -arguments and -returnType of the function): what
// the system device's functions answer, and what Metal's own library of the same data (the base _MTLDevice's newLibraryWithData:error:)
// answers. cameracaptured's prewarm trapped where the two reflections disagree.
static void reflectionCheck(NSString *path, NSArray<NSString *> *wanted) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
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
    for (NSString *name in wanted ?: [names subarrayWithRange:NSMakeRange(0, MIN(names.count, (NSUInteger)3))]) {
        for (int which = 0; which < 4; ++which) {
            id<MTLLibrary> from = (which & 1) ? apple : library;
            id function = nil;
            @try {
                function = (which & 2) ? [from newFunctionWithName:name constantValues:[MTLFunctionConstantValues new] error:&error]
                                       : [from newFunctionWithName:name];
            } @catch (NSException *e) { logf_("  %s threw %s", name.UTF8String, e.reason.UTF8String); }
            NSArray *args = nil; id ret = nil;
            @try {
                args = [function respondsToSelector:arguments] ? ((NSArray *(*)(id, SEL))objc_msgSend)(function, arguments) : nil;
                ret = [function respondsToSelector:returnType] ? ((id (*)(id, SEL))objc_msgSend)(function, returnType) : nil;
            } @catch (NSException *e) { logf_("  %s reflection threw %s", name.UTF8String, e.reason.UTF8String); }
            logf_("  %s%s %s: %s type %ld, %lu arguments, return %s", (which & 1) ? "Metal" : "device", (which & 2) ? " specialized" : "",
                  name.UTF8String, object_getClassName(function),
                  function ? (long)[(id<MTLFunction>)function functionType] : -1L, (unsigned long)args.count,
                  [[ret description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String ?: "nil");
            for (id arg in args) {
                id t = [arg respondsToSelector:sel_registerName("dataTypeDescription")] ? ((id (*)(id, SEL))objc_msgSend)(arg, sel_registerName("dataTypeDescription")) : nil;
                logf_("    %s: type %lu, access %lu, index %lu, data type %lu (%s%s%s)", [[arg name] UTF8String], (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("type")),
                      (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("access")),
                      (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("index")),
                      t ? (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(t, sel_registerName("dataType")) : 0UL, object_getClassName(t),
                      [t respondsToSelector:sel_registerName("typeName")] ? " " : "",
                      [t respondsToSelector:sel_registerName("typeName")] ? [((id (*)(id, SEL))objc_msgSend)(t, sel_registerName("typeName")) UTF8String] ?: "-" : "");
            }
        }
        error = nil;
        CIKernel *kernel = [CIKernel kernelWithFunctionName:name fromMetalLibraryData:bytes error:&error];
        logf_("  CIKernel %s: %s (%s)", name.UTF8String, kernel ? "made" : "nil", error.description.UTF8String ?: "-");
    }
}

// The distinct binding shapes Metal's reflection states over a whole Core Image kernel library (type, access, data type, the type's
// class and struct name), one example each, and the return types: the shapes the plugin gives a visible kernel's arguments.
static void bindingShapes(NSString *path) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    NSData *bytes = [NSData dataWithContentsOfFile:path];
    if (!device || !bytes) return;
    dispatch_data_t data = dispatch_data_create(bytes.bytes, bytes.length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    IMP base = class_getMethodImplementation(objc_getClass("_MTLDevice"), @selector(newLibraryWithData:error:));
    id<MTLLibrary> apple = ((id (*)(id, SEL, dispatch_data_t, NSError **))base)(device, @selector(newLibraryWithData:error:), data, &error);
    id<MTLLibrary> library = [device newLibraryWithData:data error:&error];
    NSArray *names = ((NSArray *(*)(id, SEL))objc_msgSend)(library, sel_registerName("externFunctionNames"));
    NSMutableSet *seen = [NSMutableSet set];
    SEL get = sel_registerName("arguments"), ret = sel_registerName("returnType"), dtd = sel_registerName("dataTypeDescription");
    for (NSString *name in names) {
        id function = [apple newFunctionWithName:name];
        NSArray *args = [function respondsToSelector:get] ? ((NSArray *(*)(id, SEL))objc_msgSend)(function, get) : nil;
        id r = [function respondsToSelector:ret] ? ((id (*)(id, SEL))objc_msgSend)(function, ret) : nil;
        NSString *returnShape = [NSString stringWithFormat:@"return %lu %s", r ? (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(r, sel_registerName("dataType")) : 0UL, object_getClassName(r)];
        if (![seen containsObject:returnShape]) { [seen addObject:returnShape]; logf_("shape %s (%s)", returnShape.UTF8String, name.UTF8String); }
        for (id arg in args) {
            id t = ((id (*)(id, SEL))objc_msgSend)(arg, dtd);
            const BOOL named = [t respondsToSelector:sel_registerName("typeName")];
            NSString *shape = [NSString stringWithFormat:@"type %lu access %lu index %lu array %lu data %lu %s %@",
                (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("type")),
                (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("access")),
                (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("index")),
                (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(arg, sel_registerName("arrayLength")),
                t ? (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(t, sel_registerName("dataType")) : 0UL, object_getClassName(t),
                named ? ((id (*)(id, SEL))objc_msgSend)(t, sel_registerName("typeName")) : @"-"];
            if ([seen containsObject:shape]) continue;
            [seen addObject:shape];
            logf_("shape %s (%s %s)", shape.UTF8String, name.UTF8String, [[arg name] UTF8String]);
        }
    }
    logf_("shapes: %lu kernels", (unsigned long)names.count);
}

// A visible (stitchable) function's reflection: Metal asks the GPU vendor's compiler backend for it, but the metallib carries an AIR
// reflection buffer per function (reflection section after the bitcode, the function's RFLT offset, an RBUF tag). Can Metal's own
// MTLFunctionReflectionInternal read it? Tried with the buffer and with its sized entry, as function types 5 and 6.
static void stitchableReflectionCheck(NSString *path, NSString *name) {
    NSData *file = [NSData dataWithContentsOfFile:path];
    const uint8_t *d = file.bytes; const size_t n = file.length;
    if (n < 88 || memcmp(d, "MTLB", 4)) return;
    uint64_t listAt, bitcodeAt, bitcodeSize; memcpy(&listAt, d + 24, 8); memcpy(&bitcodeAt, d + 72, 8); memcpy(&bitcodeSize, d + 80, 8);
    const size_t section = bitcodeAt + bitcodeSize;
    uint32_t count; memcpy(&count, d + listAt, 4);
    size_t at = listAt + 4; uint64_t rflt = UINT64_MAX;
    for (uint32_t i = 0; i < count && at + 4 <= n; ++i) {
        uint32_t length; memcpy(&length, d + at, 4);
        const uint8_t *e = d + at + 4, *end = d + at + length; const char *entryName = ""; uint64_t entryRflt = UINT64_MAX;
        while (e + 6 <= end && memcmp(e, "ENDT", 4)) {
            uint16_t l; memcpy(&l, e + 4, 2);
            if (!memcmp(e, "NAME", 4)) entryName = (const char *)e + 6;
            if (!memcmp(e, "RFLT", 4) && l >= 8) memcpy(&entryRflt, e + 6, 8);
            e += 6 + l;
        }
        if (!strcmp(entryName, name.UTF8String)) rflt = entryRflt;
        at += length;
    }
    if (rflt == UINT64_MAX) { logf_("stitchable: %s has no RFLT", name.UTF8String); return; }
    const uint8_t *rbuf = memmem(d + section + rflt, n - section - rflt, "RBUF", 4);
    if (!rbuf) { logf_("stitchable: no RBUF after %llx", (unsigned long long)rflt); return; }
    uint32_t rbufLength; memcpy(&rbufLength, rbuf + 4, 4);
    uint32_t entryLength; memcpy(&entryLength, rbuf - 4, 4);
    logf_("stitchable: %s RFLT %llx, RBUF at %lx, %u bytes, entry %u bytes", name.UTF8String, (unsigned long long)rflt,
          (unsigned long)(rbuf - d), rbufLength, entryLength);
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Class reflectionClass = objc_getClass("MTLFunctionReflectionInternal");
    SEL init = sel_registerName("initWithDevice:reflectionData:functionType:options:");
    SEL arguments = sel_registerName("arguments"), returnType = sel_registerName("returnType");
    for (int variant = 0; variant < 3; ++variant) {
        const uint8_t *start = variant == 0 ? rbuf + 8 : variant == 1 ? rbuf : rbuf - 4;
        const size_t length = variant == 0 ? rbufLength : variant == 1 ? rbufLength + 8 : entryLength;
        for (unsigned long type = 5; type <= 6; ++type) {
            dispatch_data_t data = dispatch_data_create(start, length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            id reflection = nil; NSArray *args = nil; id ret = nil;
            @try {
                reflection = ((id (*)(id, SEL, id, id, unsigned long, unsigned long))objc_msgSend)([reflectionClass alloc], init, device, data, type, 0);
                args = [reflection respondsToSelector:arguments] ? ((NSArray *(*)(id, SEL))objc_msgSend)(reflection, arguments) : nil;
                ret = [reflection respondsToSelector:returnType] ? ((id (*)(id, SEL))objc_msgSend)(reflection, returnType) : nil;
            } @catch (NSException *e) { logf_("  variant %d type %lu threw %s", variant, type, e.reason.UTF8String); continue; }
            logf_("  variant %d type %lu: %s, %lu arguments, return %s", variant, type, reflection ? "made" : "nil", (unsigned long)args.count,
                  [[ret description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String ?: "nil");
            for (id arg in [args subarrayWithRange:NSMakeRange(0, MIN(args.count, (NSUInteger)3))])
                logf_("    %s", [[arg description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
        }
    }
}

// CIPortraitLightingSide, whose nil output ended cameracaptured's portrait prewarm (houji root535-537): its input keys, its output with
// a plain image, and Core Image's own log lines of this process meanwhile (OSLogStore of the current process).
static void portraitFilterCheck(void) {
    NSDate *since = [NSDate date];
    NSBundle *plugin = [NSBundle bundleWithPath:@"/System/Library/CoreImage/PortraitFilters.cifilter"];
    NSError *loadError = nil;
    logf_("portrait: bundle load %d (%s), class %s", [plugin loadAndReturnError:&loadError], loadError.description.UTF8String ?: "-",
          NSClassFromString(@"CIPortraitLightingSide") ? "present" : "absent");
    CIFilter *filter = [CIFilter filterWithName:@"CIPortraitLightingSide"];
    if (!filter) filter = [NSClassFromString(@"CIPortraitLightingSide") new];
    logf_("portrait: filter %s, inputs %s", filter ? "made" : "nil", [[filter.inputKeys componentsJoinedByString:@","] UTF8String] ?: "-");
    if (filter) {
        [filter setDefaults];
        CIImage *image = [[CIImage imageWithColor:[CIColor colorWithRed:0.5 green:0.4 blue:0.3]] imageByCroppingToRect:CGRectMake(0, 0, 256, 256)];
        for (NSString *key in filter.inputKeys) {
            id value = [filter valueForKey:key];
            NSString *type = filter.attributes[key][kCIAttributeClass];
            if (!value && [type isEqualToString:@"CIVector"]) [filter setValue:[CIVector vectorWithX:128 Y:128] forKey:key];
            else if (!value && [type isEqualToString:@"NSNumber"]) [filter setValue:@0.5 forKey:key];
            else if (!value && [type isEqualToString:@"CIImage"]) [filter setValue:image forKey:key];
            logf_("portrait: input %s (%s) = %s", key.UTF8String, type.UTF8String ?: "?",
                  [[[filter valueForKey:key] description] substringToIndex:MIN([[[filter valueForKey:key] description] length], (NSUInteger)60)].UTF8String ?: "nil");
        }
        [filter setValue:image forKey:kCIInputImageKey];
        // A strength of 0 passes the image through (root539); the prewarm's is not.
        [filter setValue:@0.8 forKey:@"inputStrength"];
        CIImage *output = filter.outputImage;
        logf_("portrait: output %s", output ? output.description.UTF8String : "nil");
        if (output) {
            CIContext *context = [CIContext context];
            uint8_t pixel[4] = {0};
            [context render:output toBitmap:pixel rowBytes:4 bounds:CGRectMake(128, 128, 1, 1) format:kCIFormatRGBA8 colorSpace:nil];
            logf_("portrait: rendered pixel %u %u %u %u", pixel[0], pixel[1], pixel[2], pixel[3]);
        }
    }
    NSError *error = nil;
    OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:&error];
    OSLogEnumerator *entries = [store entriesEnumeratorWithOptions:0 position:[store positionWithDate:since]
                                                         predicate:[NSPredicate predicateWithFormat:@"subsystem BEGINSWITH 'com.apple.coreimage'"] error:&error];
    if (!entries) logf_("portrait: no log store: %s", error.description.UTF8String);
    unsigned shown = 0;
    for (OSLogEntry *entry in entries) {
        if (++shown > 60) break;
        logf_("portrait log: %s", [entry.composedMessage substringToIndex:MIN(entry.composedMessage.length, (NSUInteger)300)].UTF8String);
    }
}

// Core Image rendering through the system device, step by step (cameracaptured aborts in CIMorphologyProcessor on a nil MPS source,
// houji root544-547): a constant colour, a colour kernel, a blur, then the morphology filter, each rendered to one pixel.
static void ciRenderCheck(void) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    CIContext *context = [CIContext contextWithMTLDevice:device];
    CIImage *image = [[CIImage imageWithColor:[CIColor colorWithRed:0.5 green:0.4 blue:0.3]] imageByCroppingToRect:CGRectMake(0, 0, 64, 64)];
    NSArray *steps = @[@[@"constant", image],
                       @[@"colorControls", [image imageByApplyingFilter:@"CIColorControls" withInputParameters:@{@"inputSaturation": @0.0}]],
                       @[@"gaussianBlur", [[image imageByApplyingFilter:@"CIGaussianBlur" withInputParameters:@{@"inputRadius": @2.0}] imageByCroppingToRect:image.extent]],
                       @[@"morphologyMaximum", [[image imageByApplyingFilter:@"CIMorphologyMaximum" withInputParameters:@{@"inputRadius": @3.0}] imageByCroppingToRect:image.extent]]];
    for (NSArray *step in steps) {
        logf_("ci render: %s ...", [step[0] UTF8String]);
        static uint8_t pixels[64 * 64 * 4];
        memset(pixels, 0, sizeof pixels);
        CIRenderDestination *destination = [[CIRenderDestination alloc] initWithBitmapData:pixels width:64 height:64 bytesPerRow:256
                                                                                     format:kCIFormatRGBA8];
        NSError *error = nil;
        CIRenderTask *task = [context startTaskToRender:step[1] toDestination:destination error:&error];
        CIRenderInfo *info = [task waitUntilCompletedAndReturnError:&error];
        const uint8_t *pixel = pixels + 32 * 256 + 32 * 4;
        logf_("ci render: %s task %s info %s error %s pixel %u %u %u %u", [step[0] UTF8String], task ? "made" : "nil",
              info ? [info.description stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String : "nil",
              error.description.UTF8String ?: "-", pixel[0], pixel[1], pixel[2], pixel[3]);
    }
}

int main(int argc, char **argv) {
    // Core Image's log of this process into a file (it reads CI_LOG_FILE once), for the portrait filter check below.
    setenv("CI_LOG_FILE", "/private/var/tmp/houjicamtest-ci.log", 1);
    @autoreleasepool {
        // A daemon without an entry in the jetsam properties may keep 6 MB while inactive (killed reading a Core Image library,
        // houji root523/527/528; the job's JetsamProperties are not taken): MEMORYSTATUS_CMD_SET_MEMLIMIT_PROPERTIES, 512 MB fatal.
        struct { int32_t active; uint32_t activeAttr; int32_t inactive; uint32_t inactiveAttr; } limits = {512, 1, 512, 1};
        const int limited = memorystatus_control(7, getpid(), 0, &limits, sizeof limits);
        logf_("houjicamtest memory limit 512 MB: %d", limited);
        static dispatch_source_t jetsamTimer;
        jetsamTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                               dispatch_queue_create("houjicamtest.jetsam", DISPATCH_QUEUE_SERIAL));
        dispatch_source_set_timer(jetsamTimer, DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(jetsamTimer, ^{ watchCameracaptured(); });
        dispatch_resume(jetsamTimer);
        // PortraitFilters' kernels: cameracaptured's prewarm trapped on _pf_highKey's reflection (houji root524-526). On request only:
        // reading the reflection buffer as its sized entry crashed (root530).
        // What Metal's reflection states for Core Image's own (non-visible) kernels: the shape the plugin gives a visible one.
        const BOOL rediscovering = argc > 1 && !strcmp(argv[1], "rediscover");
        if (!rediscovering) ciRenderCheck();
        if (argc > 1 && !strcmp(argv[1], "reflection")) {
            NSString *portrait = @"/System/Library/CoreImage/PortraitFilters.cifilter/portrait_filters.metallib";
            reflectionCheck(portrait, @[@"_pf_highKey", @"_pf_kickLightKernel_pos"]);
            stitchableReflectionCheck(portrait, @"_pf_highKey");
            return 0;
        }
        logf_("houjicamtest starting (pid %d), camera authorization %ld", getpid(),
              (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]);
        NSArray *types = @[AVCaptureDeviceTypeExternal, AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeBuiltInUltraWideCamera,
                           AVCaptureDeviceTypeBuiltInTelephotoCamera, AVCaptureDeviceTypeBuiltInDualCamera,
                           AVCaptureDeviceTypeBuiltInDualWideCamera, AVCaptureDeviceTypeBuiltInTripleCamera,
                           AVCaptureDeviceTypeContinuityCamera];
        AVCaptureDevice *chosen = nil;
        // One discovery session for the whole wait, and the connection notification: houjicamd's device is published ~16 s after
        // cameracaptured connects to it, and a client that asked before then saw no device in fresh discovery sessions for 60 s
        // (houji root588, root592: first query 2 s before the device appeared).
        AVCaptureDeviceDiscoverySession *discovery =
            [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types mediaType:AVMediaTypeVideo
                                                                    position:AVCaptureDevicePositionUnspecified];
        __block AVCaptureDevice *connected = nil;
        [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureDeviceWasConnectedNotification object:nil queue:nil
                                                      usingBlock:^(NSNotification *note) {
            AVCaptureDevice *d = note.object;
            logf_("device connected: %s (%s)", d.localizedName.UTF8String, d.uniqueID.UTF8String);
            if ([d hasMediaType:AVMediaTypeVideo]) connected = d;
        }];
        for (int attempt = 0; attempt < 40 && !chosen; ++attempt) {
            // cameracaptured publishes houjicamd's device 2-20 s after connecting to it; a process that first asked before then never
            // saw it, in fresh or kept discovery sessions (houji root592, root595). A new process asks afresh: re-executed once.
            if (attempt == 10 && !rediscovering) {
                logf_("no device after 30 s: re-executing to ask again");
                execv("/usr/libexec/unixnu-houjicamtest", (char *[]){"unixnu-houjicamtest", "rediscover", NULL});
                logf_("re-exec failed: %d", errno);
            }
            // houjicamd's device ID; AVFoundation names a CoreMediaIO extension device by it.
            for (NSString *uid in @[@"6B6F7568-6A69-4361-6D65-726154656C65", @"6b6f7568-6a69-4361-6d65-726154656c65"]) {
                AVCaptureDevice *d = [AVCaptureDevice deviceWithUniqueID:uid];
                logf_("attempt %d: deviceWithUniqueID %s -> %s (type %s)", attempt, uid.UTF8String, d ? d.localizedName.UTF8String : "nil",
                      d ? d.deviceType.UTF8String : "-");
                if (d && !chosen) chosen = d;
            }
            if (chosen) break;
            logf_("attempt %d: %lu devices", attempt, (unsigned long)discovery.devices.count);
            for (AVCaptureDevice *d in discovery.devices) {
                logf_("  device %s (%s) type %s, model %s, manufacturer %s, position %ld, %lu formats", d.localizedName.UTF8String,
                      d.uniqueID.UTF8String, d.deviceType.UTF8String, d.modelID.UTF8String, d.manufacturer.UTF8String, (long)d.position,
                      (unsigned long)d.formats.count);
                if ([d.localizedName isEqualToString:@"Houji Camera"]) chosen = d;
            }
            // With no ISP cameras, cameracaptured publishes houjicamd's device as the default built-in one ("Back Camera").
            if (!chosen) chosen = discovery.devices.firstObject;
            if (!chosen) chosen = connected;
            if (!chosen) [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3]];
        }
        if (!chosen) { logf_("no capture device"); return 1; }
        logf_("using %s (%s)", chosen.localizedName.UTF8String, chosen.uniqueID.UTF8String);
        for (AVCaptureDeviceFormat *f in chosen.formats) logf_("  format %s", f.description.UTF8String);
        NSError *error = nil;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:chosen error:&error];
        if (!input) { logf_("input failed: %s", error.description.UTF8String); return 1; }
        AVCaptureSession *session = [AVCaptureSession new];
        // Standard photo preset with both video data output and photo output (verifies standard AVFoundation APIs end-to-end).
        if ([session canSetSessionPreset:AVCaptureSessionPresetPhoto]) {
            session.sessionPreset = AVCaptureSessionPresetPhoto;
            logf_("sessionPreset = AVCaptureSessionPresetPhoto");
        } else {
            session.sessionPreset = AVCaptureSessionPresetInputPriority;
            logf_("sessionPreset = AVCaptureSessionPresetInputPriority (Photo preset refused)");
        }
        if (![session canAddInput:input]) { logf_("session refuses the input"); return 1; }
        [session addInput:input];
        AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
        HCTSink *sink = [HCTSink new];
        [output setSampleBufferDelegate:sink queue:dispatch_queue_create("houjicamtest.frames", DISPATCH_QUEUE_SERIAL)];
        if (![session canAddOutput:output]) { logf_("session refuses the output"); return 1; }
        output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
        [session addOutput:output];
        AVCapturePhotoOutput *photoOutput = [AVCapturePhotoOutput new];
        BOOL hasPhotoOutput = [session canAddOutput:photoOutput];
        if (hasPhotoOutput) [session addOutput:photoOutput];
        BOOL movieRecSup = [photoOutput respondsToSelector:sel_registerName("isMovieRecordingSupported")]
            ? ((BOOL (*)(id, SEL))objc_msgSend)(photoOutput, sel_registerName("isMovieRecordingSupported")) : NO;
        logf_("photoOutput added %d, codecs=[%s], fileTypes=[%s], livePhotoSup=%d, liveCodecs=[%s], movieRecSup=%d, maxQ=%ld, maxDims=%dx%d, flash=[%s]",
              hasPhotoOutput,
              [[photoOutput.availablePhotoCodecTypes componentsJoinedByString:@","] UTF8String] ?: "-",
              [[photoOutput.availablePhotoFileTypes componentsJoinedByString:@","] UTF8String] ?: "-",
              photoOutput.isLivePhotoCaptureSupported,
              [[photoOutput.availableLivePhotoVideoCodecTypes componentsJoinedByString:@","] UTF8String] ?: "-",
              movieRecSup, (long)photoOutput.maxPhotoQualityPrioritization,
              photoOutput.maxPhotoDimensions.width, photoOutput.maxPhotoDimensions.height,
              [[photoOutput.supportedFlashModes componentsJoinedByString:@","] UTF8String] ?: "-");
        AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
        if (connection.isVideoStabilizationSupported) connection.preferredVideoStabilizationMode = AVCaptureVideoStabilizationModeOff;
        logf_("connection %s, stabilization supported %d, activeFormat %s", connection ? "made" : "missing",
              connection.isVideoStabilizationSupported, chosen.activeFormat.description.UTF8String);
        [[NSNotificationCenter defaultCenter] addObserverForName:AVCaptureSessionRuntimeErrorNotification object:session queue:nil
                                                      usingBlock:^(NSNotification *note) {
            logf_("runtime error: %s", [note.userInfo[AVCaptureSessionErrorKey] description].UTF8String);
        }];
        for (NSNotificationName name in @[AVCaptureSessionWasInterruptedNotification, AVCaptureSessionInterruptionEndedNotification,
                                          AVCaptureSessionDidStartRunningNotification, AVCaptureSessionDidStopRunningNotification])
            [[NSNotificationCenter defaultCenter] addObserverForName:name object:session queue:nil usingBlock:^(NSNotification *note) {
                logf_("%s: %s", note.name.UTF8String, note.userInfo.description.UTF8String);
            }];
        [session startRunning];
        logf_("session running: %d", session.isRunning);
        // cameracaptured builds the session's graph only after its start-up prewarm (about 50 s after the start, root585): wait up to
        // 180 s, capture a still photo once frames arrive, done after 30 frames and photo delivery.
        int photoReqAt = -1;
        for (int i = 0; i < 180 && !(sink.frames >= 30 && (!hasPhotoOutput || sink.photoDone || (photoReqAt >= 0 && i - photoReqAt >= 12))); ++i) {
            if (hasPhotoOutput && photoReqAt < 0 && sink.frames >= 5) {
                photoReqAt = i;
                AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
                logf_("requesting still photo capture...");
                @try { [photoOutput capturePhotoWithSettings:settings delegate:sink]; }
                @catch (NSException *e) { logf_("capturePhoto threw: %s", e.reason.UTF8String); sink.photoDone = YES; }
            }
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
            if (i % 10 == 9) logf_("after %d s: %u frames, photoDone %d, running %d", i + 1, sink.frames, sink.photoDone, session.isRunning);
        }
        logf_("done: %u frames, photoBytes %u", sink.frames, sink.photoBytes);
        [session stopRunning];
    }
    return 0;
}
