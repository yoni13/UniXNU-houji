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
        if (dict[@"Depth"]) {
            int err = 0;
            SEL getProp = sel_registerName("getProperty:error:");
            id supported = [self respondsToSelector:getProp]
                ? ((id (*)(id, SEL, CFStringRef, int *))objc_msgSend)(self, getProp, CFSTR("SupportedOutputs"), &err)
                : nil;
            if ([supported isKindOfClass:[NSDictionary class]] && !((NSDictionary *)supported)[@"Depth"]) {
                NSMutableDictionary *filtered = [dict mutableCopy];
                [filtered removeObjectForKey:@"Depth"];
                logf_("stripped unsupported Depth from VideoOutputHandlers (kept: %s)",
                      [[filtered allKeys] componentsJoinedByString:@","].UTF8String);
                return gOrigSetProperty(self, _cmd, property, filtered);
            }
        }
    }
    return gOrigSetProperty(self, _cmd, property, value);
}

__attribute__((constructor)) static void houjiCameraPluginInit(void) {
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
