// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjicamplg (installed as /System/Library/MediaCapture/H6ISP.mediacapture): minimal MediaCapture plugin loaded by cameracaptured
// when the kernel publishes AppleH6CamIn (hcf=1). It intentionally does not export H6ISPCaptureDeviceCreate, so CMCapture keeps
// houjicamd's CMIOExtension devices as the cameras.
// Responsibilities:
// 1. Hold an os_transaction so cameracaptured stays dirty (4310 MB active limit instead of 150 MB inactive jetsam kill).
// 2. Strip unsupported "Depth" from VideoOutputHandlers on BWFigCaptureStream (prevents -12780 graph teardown).
// 3. Map houjicamd's Front CMIOExtension device to Position=Front (2) / PortTypeFront so Camera.app flip & AVFoundation front work.
// 4. Forward requested VideoZoomFactor from BWFigVideoCaptureDevice / BWFigCaptureStream to houjicamd via mmap'd /private/var/tmp/houjicam.zoom
//    so houjicamd switches physical lenses (ultra-wide / wide / tele) on zoom.
#import <Foundation/Foundation.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <unistd.h>

static int gZoomToken = -1;

typedef int (*SetPropIMP)(id, SEL, CFStringRef, id);
static SetPropIMP gOrigSetProperty;
typedef void (*RenderSBIMP)(id, SEL, void *, id);
static RenderSBIMP gOrigRenderSB;
typedef id (*InitAttrIMP)(id, SEL, id);
static InitAttrIMP gOrigInitAttr;
typedef id (*InitDevIMP)(id, SEL, void *, id);
static InitDevIMP gOrigInitDev;
typedef id (*InitStreamIMP)(id, SEL, void *, id, int *);
static InitStreamIMP gOrigInitStream;
typedef id (*PortTypeIMP)(id, SEL);
static PortTypeIMP gOrigPortType;
typedef void (*SetZoomIMP)(id, SEL, float);
static SetZoomIMP gOrigSetZoom;
typedef void (*RampZoomRateIMP)(id, SEL, float, int, float, double, int);
static RampZoomRateIMP gOrigRampZoomRate;
typedef void (*RampZoomTuningIMP)(id, SEL, float, int, int);
static RampZoomTuningIMP gOrigRampZoomTuning;
typedef void (*ZchSetReqZoomIMP)(id, SEL, float);
static ZchSetReqZoomIMP gOrigZchSetReqZoom;
typedef void (*ZchSetZoomContIMP)(id, SEL, float, BOOL);
static ZchSetZoomContIMP gOrigZchSetZoomCont;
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

static void initZoomNotify(void) {
    if (gZoomToken < 0) {
        uint32_t st = notify_register_check("org.unixnu.houjicam.zoom", &gZoomToken);
        if (st == NOTIFY_STATUS_OK && gZoomToken >= 0) {
            notify_set_state(gZoomToken, 1000);
        }
    }
}

static void publishZoom(float z, const char *src) {
    initZoomNotify();
    static float lastZ = -1.0f;
    if (fabsf(z - lastZ) >= 0.05f) {
        logf_("zoom %.2f (%s)", z, src);
        lastZ = z;
    }
    if (gZoomToken >= 0) {
        uint64_t vz = (uint64_t)(z * 1000.0f + 0.5f);
        notify_set_state(gZoomToken, vz);
    }
}

static int hcSetProperty(id self, SEL _cmd, CFStringRef property, id value) {
    if (property && CFEqual(property, CFSTR("VideoZoomFactor")) && [value respondsToSelector:@selector(floatValue)]) {
        publishZoom([value floatValue], "stream");
    }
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

static char kFrontStreamKey;

static id hcInitSourceAttr(id self, SEL _cmd, id dict) {
    if ([dict isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)dict;
        NSString *lower = [d description].lowercaseString;
        BOOL isFront = ([lower containsString:@"front"] || [lower containsString:@"46726f6e"]);
        logf_("SourceAttributes init: name=%s pos=%s devType=%s isFront=%d",
              [[d[@"LocalizedName"] description] UTF8String] ?: "?",
              [[d[@"Position"] description] UTF8String] ?: "?",
              [[d[@"DeviceType"] description] UTF8String] ?: "?", (int)isFront);
        if (isFront) {
            NSMutableDictionary *m = [d mutableCopy];
            m[@"Position"] = @(2); // AVCaptureDevicePositionFront
            logf_("remapped Front SourceAttributes -> Position=2");
            return gOrigInitAttr(self, _cmd, m);
        }
    }
    return gOrigInitAttr(self, _cmd, dict);
}

static id hcInitDev(id self, SEL _cmd, void *fdev, id devID) {
    id res = gOrigInitDev(self, _cmd, fdev, devID);
    NSString *did = [devID description] ?: @"";
    BOOL isFront = [did.lowercaseString containsString:@"46726f6e"];
    logf_("BWFigCaptureDevice init devID=%s isFront=%d", did.UTF8String, (int)isFront);
    if (isFront && res && [res respondsToSelector:sel_registerName("streams")]) {
        NSArray *streams = ((id (*)(id, SEL))objc_msgSend)(res, sel_registerName("streams"));
        for (id s in streams) {
            objc_setAssociatedObject(s, &kFrontStreamKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            logf_("tagged Front stream %p as PortTypeFront", (__bridge void *)s);
        }
    }
    return res;
}

static id hcInitStream(id self, SEL _cmd, void *fstream, id devID, int *errOut) {
    NSString *did = [devID description] ?: @"";
    BOOL isFront = [did.lowercaseString containsString:@"46726f6e"];
    if (isFront) objc_setAssociatedObject(self, &kFrontStreamKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id res = gOrigInitStream(self, _cmd, fstream, devID, errOut);
    if (isFront && res) {
        objc_setAssociatedObject(res, &kFrontStreamKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        logf_("tagged Front stream %p in init (devID=%s)", (__bridge void *)res, did.UTF8String);
    }
    return res;
}

static id hcPortType(id self, SEL _cmd) {
    if (objc_getAssociatedObject(self, &kFrontStreamKey)) {
        return @"PortTypeFront";
    }
    return gOrigPortType(self, _cmd);
}

static void hcSetZoom(id self, SEL _cmd, float z) {
    publishZoom(z, "dev.setZoomFactor");
    gOrigSetZoom(self, _cmd, z);
}

static void hcRampZoomRate(id self, SEL _cmd, float z, int rampType, float rate, double duration, int cmdID) {
    publishZoom(z, "dev.rampZoomRate");
    gOrigRampZoomRate(self, _cmd, z, rampType, rate, duration, cmdID);
}

static void hcRampZoomTuning(id self, SEL _cmd, float z, int tuning, int cmdID) {
    publishZoom(z, "dev.rampZoomTuning");
    gOrigRampZoomTuning(self, _cmd, z, tuning, cmdID);
}

static void hcZchSetReqZoom(id self, SEL _cmd, float z) {
    publishZoom(z, "zch.setRequestedZoom");
    gOrigZchSetReqZoom(self, _cmd, z);
}

static void hcZchSetZoomCont(id self, SEL _cmd, float z, BOOL cont) {
    publishZoom(z, "zch.setZoomCont");
    gOrigZchSetZoomCont(self, _cmd, z, cont);
}

static void hcRenderSB(id self, SEL _cmd, void *sbuf, id input) {
    unsigned n = ++gIQFrames;
    if (n == 1 || n == 2 || n % 60 == 0) {
        int s = ((int (*)(id, SEL))objc_msgSend)(self, sel_registerName("syncStrategy"));
        BOOL f = ((BOOL (*)(id, SEL))objc_msgSend)(self, sel_registerName("fenceSupportEnabled"));
        logf_("BWImageQueueSinkNode renderSB #%u (sync=%d, fence=%d, sbuf=%p)", n, s, (int)f, sbuf);
    }
    gOrigRenderSB(self, _cmd, sbuf, input);
}

__attribute__((constructor)) static void houjiCameraPluginInit(void) {
    gActiveTx = os_transaction_create("org.unixnu.houjicam.active");
    initZoomNotify();
    logf_("held os_transaction %p (pid %d, zoomTok=%d)", gActiveTx, getpid(), gZoomToken);
    Class iqCls = objc_getClass("BWImageQueueSinkNode");
    if (iqCls) {
        Method rm = class_getInstanceMethod(iqCls, sel_registerName("renderSampleBuffer:forInput:"));
        if (rm) gOrigRenderSB = (RenderSBIMP)method_setImplementation(rm, (IMP)hcRenderSB);
    }
    Class attrCls = objc_getClass("FigCaptureSourceAttributes");
    if (attrCls) {
        Method am = class_getInstanceMethod(attrCls, sel_registerName("initWithAttributesDictionary:"));
        if (am) gOrigInitAttr = (InitAttrIMP)method_setImplementation(am, (IMP)hcInitSourceAttr);
        logf_("hooked FigCaptureSourceAttributes initWithAttributesDictionary: (%p)", gOrigInitAttr);
    }
    Class vdevCls = objc_getClass("BWFigVideoCaptureDevice");
    if (vdevCls) {
        Method zm = class_getInstanceMethod(vdevCls, sel_registerName("setZoomFactor:"));
        if (zm) gOrigSetZoom = (SetZoomIMP)method_setImplementation(zm, (IMP)hcSetZoom);
        Method rrm = class_getInstanceMethod(vdevCls, sel_registerName("rampToVideoZoomFactor:withRampType:rate:duration:commandID:"));
        if (rrm) gOrigRampZoomRate = (RampZoomRateIMP)method_setImplementation(rrm, (IMP)hcRampZoomRate);
        Method rtm = class_getInstanceMethod(vdevCls, sel_registerName("rampToVideoZoomFactor:withTuning:commandID:"));
        if (rtm) gOrigRampZoomTuning = (RampZoomTuningIMP)method_setImplementation(rtm, (IMP)hcRampZoomTuning);
        logf_("hooked BWFigVideoCaptureDevice zoom (%p, %p, %p)", gOrigSetZoom, gOrigRampZoomRate, gOrigRampZoomTuning);
    }
    Class zchCls = objc_getClass("BWZoomCommandHandler");
    if (zchCls) {
        Method zrm = class_getInstanceMethod(zchCls, sel_registerName("setRequestedZoomFactor:"));
        if (zrm) gOrigZchSetReqZoom = (ZchSetReqZoomIMP)method_setImplementation(zrm, (IMP)hcZchSetReqZoom);
        Method zcm = class_getInstanceMethod(zchCls, sel_registerName("setZoomFactor:continueExistingRamp:"));
        if (zcm) gOrigZchSetZoomCont = (ZchSetZoomContIMP)method_setImplementation(zcm, (IMP)hcZchSetZoomCont);
        logf_("hooked BWZoomCommandHandler zoom (%p, %p)", gOrigZchSetReqZoom, gOrigZchSetZoomCont);
    }
    Class devCls = objc_getClass("BWFigCaptureDevice");
    if (devCls) {
        Method dm = class_getInstanceMethod(devCls, sel_registerName("initWithFigCaptureDevice:deviceID:"));
        if (dm) gOrigInitDev = (InitDevIMP)method_setImplementation(dm, (IMP)hcInitDev);
    }
    Class cls = objc_getClass("BWFigCaptureStream");
    if (cls) {
        Method m = class_getInstanceMethod(cls, sel_registerName("setProperty:value:"));
        if (m) gOrigSetProperty = (SetPropIMP)method_setImplementation(m, (IMP)hcSetProperty);
        Method sm = class_getInstanceMethod(cls, sel_registerName("initWithFigCaptureStream:deviceID:errOut:"));
        if (sm) gOrigInitStream = (InitStreamIMP)method_setImplementation(sm, (IMP)hcInitStream);
        Method pm = class_getInstanceMethod(cls, sel_registerName("portType"));
        if (pm) gOrigPortType = (PortTypeIMP)method_setImplementation(pm, (IMP)hcPortType);
        logf_("installed BWFigCaptureStream hooks (pid %d, init=%p portType=%p)", getpid(), gOrigInitStream, gOrigPortType);
    }
}
