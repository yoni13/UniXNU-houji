// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamplg (installed as /System/Library/MediaCapture/H6ISP.mediacapture): minimal MediaCapture plugin loaded by cameracaptured
// when the kernel publishes AppleH6CamIn (hcf=1). It intentionally does not export H6ISPCaptureDeviceCreate, so CMCapture keeps
// houjicamd's CMIOExtension device as the Back Camera. Under kern.hv_vmm_present=1, CMCapture remaps external CMIOExtension cameras
// to BuiltIn Wide (deviceType 2), and -[BWMultiStreamCameraSourceNode _registerStreamOutputHandlers] unconditionally adds "Depth"
// to VideoOutputHandlers for built-in types even when "Depth" is not in SupportedOutputs; _CMIOExtensionFigCaptureStreamSetProperty
// then returns -12780 and tears down the graph. This plugin strips unsupported "Depth" from VideoOutputHandlers on BWFigCaptureStream.
#import <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdio.h>

typedef int (*SetPropIMP)(id, SEL, CFStringRef, id);
static SetPropIMP gOrigSetProperty;
typedef void (*RenderSBIMP)(id, SEL, void *, id);
static RenderSBIMP gOrigRenderSB;
typedef void (*SetSyncIMP)(id, SEL, int);
static SetSyncIMP gOrigSetSync;
typedef void (*SetFenceIMP)(id, SEL, BOOL);
static SetFenceIMP gOrigSetFence;
static unsigned gIQFrames;
extern void *os_transaction_create(const char *description);
static void *gActiveTx;

static void logf_(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    FILE *f = fopen("/private/var/tmp/houjicamplg.log", "a");
    if (f) {
        fprintf(f, "%.3f ", CFAbsoluteTimeGetCurrent());
        vfprintf(f, fmt, ap);
        fputc('\n', f);
        fclose(f);
    }
    va_end(ap);
    va_start(ap, fmt);
    fprintf(stderr, "houjicamplg: ");
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    fflush(stderr);
    va_end(ap);
}

static int hcSetProperty(id self, SEL _cmd, CFStringRef property, id value) {
    if (property && CFEqual(property, CFSTR("VideoOutputHandlers")) && [value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)value;
        logf_("VideoOutputHandlers set: keys=[%s]", [[dict allKeys] componentsJoinedByString:@","].UTF8String);
        if (dict[@"Depth"]) {
            int err = 0;
            SEL getProp = sel_registerName("getProperty:error:");
            BOOL depthSupported = NO;
            if ([self respondsToSelector:getProp]) {
                id formats = ((id (*)(id, SEL, CFStringRef, int *))objc_msgSend)(self, getProp, CFSTR("SupportedFormatsArray"), &err);
                id idxNum = ((id (*)(id, SEL, CFStringRef, int *))objc_msgSend)(self, getProp, CFSTR("FormatIndex"), &err);
                NSUInteger idx = [idxNum respondsToSelector:@selector(unsignedIntegerValue)] ? [idxNum unsignedIntegerValue] : 0;
                if ([formats isKindOfClass:[NSArray class]] && idx < [(NSArray *)formats count]) {
                    id fmt = [(NSArray *)formats objectAtIndex:idx];
                    if ([fmt isKindOfClass:[NSDictionary class]]) {
                        id supported = ((NSDictionary *)fmt)[@"SupportedOutputs"];
                        if ([supported isKindOfClass:[NSDictionary class]] && ((NSDictionary *)supported)[@"Depth"]) {
                            depthSupported = YES;
                        }
                    }
                }
            }
            if (!depthSupported) {
                NSMutableDictionary *filtered = [dict mutableCopy];
                [filtered removeObjectForKey:@"Depth"];
                int rc = gOrigSetProperty(self, _cmd, property, filtered);
                logf_("stripped unsupported Depth from VideoOutputHandlers (kept: [%s]) -> rc=%d",
                      [[filtered allKeys] componentsJoinedByString:@","].UTF8String, rc);
                return rc;
            }
        }
    }
    return gOrigSetProperty(self, _cmd, property, value);
}

static void hcSetSyncStrategy(id self, SEL _cmd, int strategy) {
    logf_("BWImageQueueSinkNode setSyncStrategy:%d -> forcing 0 (immediate)", strategy);
    gOrigSetSync(self, _cmd, 0);
}

static void hcSetFenceSupport(id self, SEL _cmd, BOOL enabled) {
    logf_("BWImageQueueSinkNode setFenceSupportEnabled:%d -> forcing 0", (int)enabled);
    gOrigSetFence(self, _cmd, NO);
}

static void hcRenderSB(id self, SEL _cmd, void *sbuf, id input) {
    unsigned n = ++gIQFrames;
    if (n == 1 || n == 2 || n % 30 == 0) {
        int s = ((int (*)(id, SEL))objc_msgSend)(self, sel_registerName("syncStrategy"));
        BOOL f = ((BOOL (*)(id, SEL))objc_msgSend)(self, sel_registerName("fenceSupportEnabled"));
        logf_("BWImageQueueSinkNode renderSB #%u (sync=%d, fence=%d, sbuf=%p)", n, s, (int)f, sbuf);
    }
    gOrigRenderSB(self, _cmd, sbuf, input);
}

__attribute__((constructor)) static void houjiCameraPluginInit(void) {
    // Hold an XPC transaction so cameracaptured stays dirty (ActiveSoftMemoryLimit 4310 MB) instead of being jetsam-killed at its
    // 150 MB InactiveHardMemoryLimit while Turnip/Adreno prewarm GPU buffer objects (~314 MiB) remain mapped.
    gActiveTx = os_transaction_create("org.unixnu.houjicam.active");
    logf_("held os_transaction %p (pid %d)", gActiveTx, getpid());
    Class iqCls = objc_getClass("BWImageQueueSinkNode");
    if (iqCls) {
        Method rm = class_getInstanceMethod(iqCls, sel_registerName("renderSampleBuffer:forInput:"));
        if (rm) gOrigRenderSB = (RenderSBIMP)method_setImplementation(rm, (IMP)hcRenderSB);
        Method sm = class_getInstanceMethod(iqCls, sel_registerName("setSyncStrategy:"));
        if (sm) gOrigSetSync = (SetSyncIMP)method_setImplementation(sm, (IMP)hcSetSyncStrategy);
        Method fm = class_getInstanceMethod(iqCls, sel_registerName("setFenceSupportEnabled:"));
        if (fm) gOrigSetFence = (SetFenceIMP)method_setImplementation(fm, (IMP)hcSetFenceSupport);
        logf_("hooked BWImageQueueSinkNode (render=%p sync=%p fence=%p)", gOrigRenderSB, gOrigSetSync, gOrigSetFence);
    }
    Class cls = objc_getClass("BWFigCaptureStream");
    if (!cls) {
        logf_("BWFigCaptureStream class not found");
        return;
    }
    Method m = class_getInstanceMethod(cls, sel_registerName("setProperty:value:"));
    if (!m) {
        logf_("-[BWFigCaptureStream setProperty:value:] not found");
        return;
    }
    gOrigSetProperty = (SetPropIMP)method_setImplementation(m, (IMP)hcSetProperty);
    logf_("installed BWFigCaptureStream VideoOutputHandlers filter (pid %d)", getpid());
}
